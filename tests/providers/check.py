"""Drive built noko executables through `noko provider` and its loopback host.

usage: check.py WORK_DIR NOKO [NOKO...]

Each binary (checked and optimized) runs offline with a synthetic private HOME,
ambient traps and its own profile root inside WORK_DIR. HTTP goes only to the
announced ephemeral IPv4 loopback listener. A failure prints evidence and
exits 1.
"""
import fcntl
import http.client
import json
import os
import pathlib
import re
import socket
import sqlite3
import subprocess
import sys
import threading
import time

SECRET = "sk-SENTINEL-providers-secret-0123456789"
TOKEN = "0123456789abcdef" * 4
KEY_NAME = "NOKO_SYNTHETIC_TEST_KEY"
BUILTINS = ["claude-code", "codex", "cursor-acp", "kiro-acp", "muse-acp", "opencode-acp", "pi-rpc",
            "antigravity", "openai", "anthropic", "gemini", "openrouter", "typesafe"]
FORBIDDEN = {"errors": [{"message": "scope_insufficient", "extensions": {"code": "FORBIDDEN"}}]}
FAILED = {"data": None, "errors": [{"message": "provider operation failed", "extensions": {"code": "PROVIDER_ERROR"}}]}
failures = []
checked = 0


def check(cond, what, detail=""):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what} {detail}")


class Env:
    def __init__(self, work, binary, label):
        self.bin = binary
        self.base = pathlib.Path(work) / label
        self.base.mkdir(mode=0o700)
        self.home = self.base / "home dir"
        self.home.mkdir(mode=0o700)
        # No model name is built in: these are the user's own defaults.
        config = self.home / ".noko" / "nokoapp"
        config.mkdir(mode=0o700, parents=True)
        os.chmod(self.home / ".noko", 0o700)
        os.chmod(config, 0o700)
        (config / "models.conf").write_text("format=noko-models-1\nrevision=1\nroute=claude-code\n"
                                            "user=fake-claude-default\nroute=codex\nuser=fake-codex-default\n"
                                            "route=antigravity\nuser=fake-agy-default\n")
        os.chmod(config / "models.conf", 0o600)
        self.root = self.base / "zone cfg"
        self.root.mkdir(mode=0o700)
        os.chmod(self.root, 0o700)
        self.root = pathlib.Path(os.path.realpath(self.root))
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home), KEY_NAME: SECRET,
                    "OPENAI_API_KEY": SECRET, "http_proxy": "http://127.0.0.1:9", "https_proxy": "http://127.0.0.1:9"}
        for name in ("dev", "second"):
            result = self.raw("config", "init", *self.loc(name))
            check(result.returncode == 0, "profile init", result.stderr)

    def loc(self, name="dev"):
        return ["--profile-dir", str(self.root), "--profile", name]

    def raw(self, *args):
        return subprocess.run([self.bin, *args], capture_output=True, text=True, timeout=60, env=self.env, cwd=self.base)

    def run(self, *args, name="dev", actor=None):
        extra = ["--actor", actor] if actor else []
        result = self.raw("provider", *args, *self.loc(name), *extra)
        for channel in (result.stdout, result.stderr):
            check(SECRET not in channel and TOKEN not in channel, "no secret on a channel", args)
        return result

    def ok(self, *args, **kw):
        result = self.run(*args, **kw)
        check(result.returncode == 0 and result.stderr == "", f"success {args}", f"{result.returncode} {result.stderr}")
        return result.stdout

    def refused(self, code, reason, *args, **kw):
        result = self.run(*args, **kw)
        check(result.returncode == code and result.stdout == "" and result.stderr == f"noko: error: provider: {reason}\n",
              f"refusal {reason} {args}", f"{result.returncode} {result.stdout!r} {result.stderr!r}")

    def view(self, **kw):
        return json.loads(self.ok("list", "--output", "json", **kw))

    def entry(self, ident, **kw):
        found = [p for p in self.view(**kw)["providers"] if p["id"] == ident]
        return found[0] if found else None

    def database(self, name="dev"):
        path = self.root / name / "providers.db"
        return path.read_bytes() if path.exists() else None

    def serve(self, operation, expected=None, name="dev"):
        args = [self.bin, "provider", "serve", "--once", "--operation", operation, *self.loc(name)]
        if expected is not None:
            args += ["--expected-revision", str(expected)]
        process = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   text=True, env=self.env, cwd=self.base)
        process.stdin.write(TOKEN + "\n")
        process.stdin.close()
        line = process.stdout.readline().strip()
        check(line.startswith("http://127.0.0.1:") and line.endswith("/graphql"), "announcement", line)
        return process, int(line.split(":")[2].split("/")[0])

    def finish(self, process):
        try:
            process.wait(timeout=70)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
        out, err = process.stdout.read(), process.stderr.read()
        process.stdout.close()
        process.stderr.close()
        check(SECRET not in out + err and TOKEN not in out + err, "host channels are redacted")

    def post(self, port, body, token=TOKEN, host=None):
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
        headers = {"Content-Type": "application/json", "Authorization": f"Bearer {token}"}
        if host:
            headers["Host"] = host
        try:
            connection.request("POST", "/graphql", body=body, headers=headers)
            response = connection.getresponse()
            return response.status, response.read().decode()
        finally:
            connection.close()

    def raw_http(self, port, headers, body=b"", hang_up=False):
        """Send exact header lines. Returns the status, or None when hanging up or without a reply."""
        sent = b""
        if headers:
            lines = ["POST /graphql HTTP/1.1", *headers, "", ""]
            sent = "\r\n".join(lines).encode() + body
        reply = b""
        with socket.create_connection(("127.0.0.1", port), timeout=30) as connection:
            connection.sendall(sent)
            if hang_up:
                return None
            try:
                while chunk := connection.recv(65536):
                    reply += chunk
            except ConnectionResetError:
                pass
        parts = reply.split(b" ", 2)
        return int(parts[1]) if len(parts) > 1 and parts[1].isdigit() else None

    def graphql(self, operation, query, expected=None, name="dev"):
        process, port = self.serve(operation, expected, name)
        _, text = self.post(port, json.dumps({"query": query}))
        self.finish(process)
        for secret in (SECRET, TOKEN, KEY_NAME, str(self.root)):
            check(secret not in text, "response is redacted", operation)
        return json.loads(text)


def contract(env):
    listed = env.view()
    check(listed["revision"] == "0" and [p["id"] for p in listed["providers"]] == BUILTINS, "built-ins at revision zero")
    check(env.database() is None, "reads create nothing")
    env.refused(3, "stale_revision", "add", "--id", "fixture", "--driver", "codex", "--expected-revision", "4")
    check(env.database() is None, "a refused write creates nothing")

    out = env.ok("add", "--id", "fixture", "--driver", "codex", "--custom-model", "model-one",
                 "--custom-model", "model-one", "--expected-revision", "0")
    check(out == "", "add is silent")
    out = env.ok("update", "fixture", "--custom-model", "model-one", "--custom-model", "model-two",
                 "--custom-model", "model-two", "--expected-revision", "1")
    check(out == "", "update is silent")
    entry = env.entry("fixture")
    check([m["id"] for m in entry["custom_models"]] == ["model-one", "model-two"], "deduplicated declarations", entry)
    check(list(entry) == ["id", "driver", "built_in", "availability", "failures", "probed_at", "custom_models", "models"],
          "exact keys", list(entry))
    check(entry["availability"] is None and entry["failures"] == [] and entry["probed_at"] is None, "no report before refresh")
    default = env.entry("codex")["models"]
    check(len(default) == 1 and default[0]["sources"] == ["default"] and default[0]["reasoning_efforts"] == ["medium"],
          "built-in default", default)
    check([m["id"] for m in entry["models"]] == [default[0]["id"], "model-one", "model-two"], "ordered union")

    env.ok("add", "--id", "remaining", "--driver", "codex", "--custom-model", "z", "--custom-model", "a",
           "--custom-model", "z", "--custom-model", default[0]["id"], "--expected-revision", "2")
    models = env.entry("remaining")["models"]
    check([m["id"] for m in models] == [default[0]["id"], "z", "a"], "sibling order and overlap", models)
    check(models[0]["sources"] == ["default", "custom"], "both source tags")

    env.refused(3, "exists", "add", "--id", "fixture", "--driver", "codex", "--expected-revision", "3")
    env.refused(1, "reserved", "add", "--id", "codex", "--driver", "codex", "--expected-revision", "3")
    env.refused(1, "reserved", "remove", "codex", "--expected-revision", "3")
    env.refused(1, "missing", "remove", "absent", "--expected-revision", "3")
    env.refused(1, "missing", "show", "absent")
    env.refused(2, "bad_value", "add", "--id", "a", "--driver", "cursor", "--expected-revision", "3")
    env.refused(2, "bad_revision", "remove", "fixture", "--expected-revision", "03")
    before = env.database()
    for option in ("--account", "--provider-name", "--provider-proxy"):
        result = env.run("add", "--id", "x", "--driver", "codex", option, "synthetic", "--expected-revision", "3")
        check(result.returncode == 2 and result.stdout == "" and result.stderr != "", f"unsupported {option}")
    check(env.database() == before, "refusals change nothing")

    removed = env.ok("remove", "fixture", "--expected-revision", "3")
    expected_rows = "".join(f"id: {ident}\n" for ident in BUILTINS + ["remaining"])
    check(removed == expected_rows, "removal prints the exact remaining list", removed)
    env.refused(3, "stale_revision", "remove", "remaining", "--expected-revision", "3")
    env.ok("add", "--id", "fixture", "--driver", "codex", "--expected-revision", "4")
    check(env.entry("fixture")["custom_models"] == [], "re-add starts empty")
    env.refused(3, "stale_revision", "remove", "fixture", "--expected-revision", "3")
    check(env.entry("fixture") is not None, "a stale remove keeps the recreated entry")


def observations(env):
    env.ok("add", "--id", "fixture-api", "--driver", "openai", "--api-key-env", KEY_NAME, "--expected-revision", "5")
    out = env.ok("refresh", "fixture-api", "--expected-revision", "6")
    check(out == "id: fixture-api\navailability: unknown\n", "undeclared is unknown", out)
    source = env.root / "dev" / "provider-observations"
    source.write_text("local fixture-api openai configured\nlocal codex codex failed\nother remaining codex unavailable\n")
    os.chmod(source, 0o600)
    env.ok("refresh", "--expected-revision", "7")
    check(env.entry("fixture-api")["availability"] == "configured", "declared configured")
    codex = env.entry("codex")
    check(codex["availability"] == "failed" and codex["failures"] == ["observation_failed"], "declared failure")
    check(env.entry("remaining")["availability"] == "unknown", "another actor's declaration is invisible")
    source.write_text("local fixture-api openai yes\n")
    before = env.database()
    env.refused(1, "source_unreadable", "refresh", "--expected-revision", "8")
    check(env.database() == before, "a failed source changes nothing")
    source.unlink()
    check(SECRET.encode() not in env.database(), "the named environment value is never stored")


def privacy(env):
    env.ok("add", "--id", "fixture", "--driver", "codex", "--custom-model", "canary-other-actor",
           "--expected-revision", "0", actor="other")
    env.ok("add", "--id", "fixture", "--driver", "codex", "--custom-model", "canary-second-profile",
           "--expected-revision", "0", name="second")
    mine = env.ok("list", "--output", "json")
    check("canary" not in mine, "no cross-actor or cross-profile view")
    check("canary-second-profile" not in env.ok("list", "--output", "json", actor="other"), "profiles are isolated")
    env.refused(1, "missing", "show", "fixture-api", actor="other")
    env.refused(1, "missing", "show", "fixture-api", name="second")


def loopback(env):
    revision = int(env.view()["revision"])
    add = ('mutation { saveProviderInstance(input:{instanceId:"wire",driver:"codex",'
           'customModels:["w","w"]}) { revision provider { instanceId models { id sources } } } }')
    before = env.database()
    check(env.graphql("list", add) == FORBIDDEN, "denied mutation")
    check(env.database() == before, "denied mutation changes nothing")
    check(env.graphql("add", add, revision - 1) == FAILED, "stale mutation")
    check(env.database() == before, "stale mutation changes nothing")

    process, port = env.serve("add", revision)
    status, _ = env.post(port, json.dumps({"query": add}), token="f" * 64)
    env.finish(process)
    check(status == 401 and env.database() == before, "wrong bearer", status)
    process, port = env.serve("add", revision)
    status, _ = env.post(port, json.dumps({"query": add}), host="localhost:1")
    env.finish(process)
    check(status == 401 and env.database() == before, "wrong host", status)
    for body in ("{", json.dumps({"query": "mutation { saveProviderInstance("}),
                 json.dumps({"query": add.replace("revision provider", "revision nope provider")})):
        process, port = env.serve("add", revision)
        _, text = env.post(port, body)
        env.finish(process)
        check("errors" in json.loads(text) and env.database() == before, "malformed document", text)

    saved = env.graphql("add", add, revision)["data"]["saveProviderInstance"]
    check(saved["revision"] == str(revision + 1), "committed revision", saved)
    check([m["id"] for m in env.entry("wire")["custom_models"]] == ["w"], "CLI reads the HTTP write")

    shown = env.graphql("show", '{ one: provider(instanceId:"wire") { revision origin { remote verified connection } '
                                'provider { builtIn driver account label version authentication } } }')
    check(shown == {"data": {"one": {"revision": str(revision + 1),
                                     "origin": {"remote": "local", "verified": True, "connection": "local"},
                                     "provider": {"builtIn": False, "driver": "codex", "account": None, "label": None,
                                                  "version": None, "authentication": None}}}}, "exact show", shown)
    listed = env.graphql("list", '{ modelCatalog(providerInstanceId:"wire") { providers { instanceId } } }')
    check(listed == {"data": {"modelCatalog": {"providers": [{"instanceId": "wire"}]}}}, "filtered catalog", listed)
    listed = env.graphql("list", "{ providers { providers { instanceId } } }")
    check([p["instanceId"] for p in listed["data"]["providers"]["providers"]] == [p["id"] for p in env.view()["providers"]],
          "CLI and HTTP order agree")
    check(env.graphql("show", '{ provider(instanceId:"absent") { revision } }') == FAILED, "absent show")

    refreshed = env.graphql("refresh", 'mutation { refreshProviders(input:{instanceId:"wire"}) '
                                       '{ providers { instanceId availability probedAt } } }', revision + 1)
    rows = refreshed["data"]["refreshProviders"]["providers"]
    check(len(rows) == 1 and rows[0]["availability"] == "unknown" and rows[0]["probedAt"].isdigit(), "refresh", rows)
    removed = env.graphql("remove", 'mutation { removeProviderInstance(input:{instanceId:"wire"}) '
                                    '{ revision providers { instanceId } } }', revision + 2)
    removed = removed["data"]["removeProviderInstance"]
    check(removed["revision"] == str(revision + 3), "remove revision")
    check([p["instanceId"] for p in removed["providers"]] == [p["id"] for p in env.view()["providers"]], "remaining list")
    check(env.entry("wire") is None, "removed after reopen")

    process, port = env.serve("list")
    env.post(port, json.dumps({"query": "{ providers { revision } }"}))
    env.finish(process)
    try:
        env.post(port, json.dumps({"query": "{ providers { revision } }"}))
        check(False, "one request only")
    except OSError:
        check(True, "one request only")


def requests(env):
    """Transport and request validation. Every refusal leaves the database bytes unchanged."""
    revision = int(env.view()["revision"])
    before = env.database()
    doc = ("mutation Save($input: SaveProviderInstanceInput!) "
           "{ saveProviderInstance(input: $input) { revision } }")
    good = {"instanceId": "wire-vars", "driver": "codex", "customModels": ["w", "w"]}
    body = json.dumps({"query": doc, "operationName": "Save", "variables": {"input": good}}).encode()

    def headers(port, length=len(body), host=1, auth=1):
        return ([f"Host: 127.0.0.1:{port}"] * host + [f"Authorization: Bearer {TOKEN}"] * auth
                + ["Content-Type: application/json", f"Content-Length: {length}"])

    for label, status, options in (("duplicate host", 400, {"host": 2}), ("duplicate bearer", 401, {"auth": 2}),
                                   ("missing bearer", 401, {"auth": 0})):
        process, port = env.serve("add", revision)
        got = env.raw_http(port, headers(port, **options), body)
        env.finish(process)
        check(got == status and env.database() == before, label, got)

    for label, sent in (("disconnect mid body", body[: len(body) // 2]), ("disconnect before any byte", None)):
        process, port = env.serve("add", revision)
        if sent is None:
            env.raw_http(port, [], hang_up=True)
        else:
            env.raw_http(port, headers(port), sent, hang_up=True)
        env.finish(process)
        check(env.database() == before, label)
        try:
            env.post(port, body)
            check(False, f"{label} consumes the one attempt")
        except OSError:
            check(True, f"{label} consumes the one attempt")

    listing = json.dumps({"query": "{ providers { revision } }"})
    process, port = env.serve("list")
    status, text = env.post(port, listing + " " * (32768 - len(listing)))
    env.finish(process)
    check(status == 200 and "errors" not in json.loads(text), "body at the limit", status)
    process, port = env.serve("list")
    got = env.raw_http(port, headers(port, length=32769))
    env.finish(process)
    check(got == 413, "body over the limit", got)

    variables = {"input": good}
    refused = [
        ("missing variables", {"query": doc}),
        ("wrong variable type", {"query": doc, "variables": {"input": {**good, "instanceId": 5}}}),
        ("proxy input", {"query": doc, "variables": {"input": {**good, "proxy": "http://127.0.0.1:9"}}}),
        ("account input", {"query": doc, "variables": {"input": {**good, "account": "x"}}}),
        ("unknown operationName", {"query": doc, "operationName": "Other", "variables": variables}),
        ("forged authority", {"query": doc, "variables": variables, "principal": "local"}),
        ("ambiguous operations", {"query": doc + " query Read { providers { revision } }", "variables": variables}),
        ("oversized document", {"query": doc + " " * 9000, "variables": variables}),
    ]
    encoded = [(label, json.dumps(value)) for label, value in refused]
    encoded.append(("duplicate variables", body.decode()[:-1] + ',"variables":{}}'))
    for label, payload in encoded:
        process, port = env.serve("add", revision)
        _, text = env.post(port, payload)
        env.finish(process)
        check("errors" in json.loads(text) and env.database() == before, label, text)

    add = 'mutation { saveProviderInstance(input:{instanceId:"wire-vars",driver:"codex"}) { revision } }'
    remove = 'mutation { removeProviderInstance(input:{instanceId:"remaining"}) { revision } }'
    check(env.graphql("remove", add, revision) == FORBIDDEN, "add under a remove grant")
    check(env.graphql("add", remove, revision) == FORBIDDEN, "remove under an add grant")
    check(env.database() == before, "wrong grants change nothing")

    process, port = env.serve("add", revision)
    _, text = env.post(port, body)
    env.finish(process)
    check(json.loads(text) == {"data": {"saveProviderInstance": {"revision": str(revision + 1)}}},
          "variables and operationName commit", text)
    entry = env.entry("wire-vars")
    check(entry is not None and [m["id"] for m in entry["custom_models"]] == ["w"], "variable declarations deduplicate")
    env.ok("remove", "wire-vars", "--expected-revision", str(revision + 1))


SAVE_DOC = ("mutation Save($input: SaveProviderInstanceInput!) { saveProviderInstance(input: $input) { revision "
            "origin { remote serverId serverName verified connection observedAt } provider { instanceId driver label "
            "account authentication version availability origin { observedAt } models { id sources serviceTiers modes "
            "label observedAt origin { remote } } } } }")
LEGACY_REGISTRATIONS = ("CREATE TABLE registrations (namespace TEXT NOT NULL, id TEXT NOT NULL, driver TEXT NOT NULL, "
                        "env TEXT NOT NULL, PRIMARY KEY(namespace,id)) STRICT")


def send(env, operation, payload, revision):
    """One typed request through a fresh listener. Returns the decoded response."""
    process, port = env.serve(operation, revision)
    _, text = env.post(port, json.dumps(payload))
    env.finish(process)
    for secret in (SECRET, TOKEN, KEY_NAME, "NOKO_OTHER_NAME", str(env.root)):
        check(secret not in text, "typed response is redacted", operation)
    return json.loads(text)


def save(env, operation, values, revision):
    return send(env, operation, {"query": SAVE_DOC, "operationName": "Save", "variables": {"input": values}}, revision)


def private_row(env, columns="driver, env, label"):
    connection = sqlite3.connect(env.root / "dev" / "providers.db")
    row = connection.execute(f"SELECT {columns} FROM registrations WHERE namespace='local' AND id='typed'").fetchone()
    connection.close()
    return row


def untouched(env):
    """Every private row that a typed write to local `typed` must leave alone."""
    connection = sqlite3.connect(env.root / "dev" / "providers.db")
    rows = [sorted(connection.execute(f"SELECT * FROM {table} WHERE NOT (namespace='local' AND id='typed')").fetchall())
            for table in ("registrations", "models", "observations")]
    rows.append(sorted(connection.execute("SELECT * FROM heads WHERE namespace<>'local'").fetchall()))
    connection.close()
    return rows


def typed(env):
    """Partial typed updates with independent readback, then refusals with unchanged bytes."""
    head = lambda: int(env.view()["revision"])

    def saved(operation, values, label, models, availability):
        revision = head()
        reply = save(env, operation, values, revision)
        payload = reply.get("data", {}).get("saveProviderInstance") or {}
        provider = payload.get("provider") or {}
        stamp = payload.get("origin", {}).get("observedAt", "")
        check(re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", stamp) is not None, "RFC 3339 origin", reply)
        check(payload.get("origin") == {"remote": "local", "serverId": None, "serverName": None, "verified": True,
                                        "connection": "local", "observedAt": stamp}, "exact origin", reply)
        check(provider == {"instanceId": "typed", "driver": "openai", "label": label, "account": None,
                           "authentication": None, "version": None, "availability": availability,
                           "origin": {"observedAt": stamp},
                           "models": [{"id": m, "sources": ["custom"], "serviceTiers": [], "modes": [], "label": None,
                                       "observedAt": None, "origin": None} for m in models]},
              "exact provider", reply)
        check(payload.get("revision") == str(revision + 1) and head() == revision + 1, "one advance", reply)
        check([m["id"] for m in env.entry("typed")["custom_models"]] == models, "CLI readback", values)
        catalog = env.graphql("list", '{ modelCatalog(providerInstanceId:"typed") { origin { remote } '
                                      'providers { label models { id } } } }')
        check(catalog == {"data": {"modelCatalog": {"origin": {"remote": "local"}, "providers": [
            {"label": label, "models": [{"id": m} for m in models]}]}}}, "catalog readback", catalog)

    others = untouched(env)
    check({"local", "other"} <= {row[0] for row in others[0]}, "siblings and a foreign owner exist", others)
    saved("add", {"instanceId": "typed", "driver": "openai", "label": "First", "apiKeyEnvironment": KEY_NAME,
                  "customModels": ["m", "m"]}, "First", ["m"], None)
    env.ok("refresh", "typed", "--expected-revision", str(head()))
    saved("update", {"instanceId": "typed"}, "First", ["m"], "unknown")
    saved("update", {"instanceId": "typed", "label": "Second", "driver": None, "customModels": None,
                     "apiKeyEnvironment": None, "account": None, "providerName": None, "providerProxy": None},
          "Second", ["m"], None)
    check(private_row(env) == ("openai", KEY_NAME, "Second"), "label change keeps the rest", private_row(env))
    env.ok("refresh", "typed", "--expected-revision", str(head()))
    saved("update", {"instanceId": "typed", "apiKeyEnvironment": "NOKO_OTHER_NAME"}, "Second", ["m"], None)
    check(private_row(env) == ("openai", "NOKO_OTHER_NAME", "Second"), "environment change", private_row(env))
    saved("update", {"instanceId": "typed", "driver": "openai", "customModels": ["n", "o", "n"]},
          "Second", ["n", "o"], None)
    saved("update", {"instanceId": "typed", "customModels": []}, "Second", [], None)
    env.ok("update", "typed", "--custom-model", "cli", "--expected-revision", str(head()))
    check(private_row(env) == ("openai", "NOKO_OTHER_NAME", "Second"), "CLI update keeps the label")

    # Field variables and an inline literal behave like the whole input variable.
    selection = "{ revision provider { label models { id } } } }"
    fields = ("mutation Fields($id: String!, $label: String, $models: [String!]) { "
              "saveProviderInstance(input:{instanceId:$id,label:$label,customModels:$models}) " + selection)
    inline = 'mutation { saveProviderInstance(input:{instanceId:"typed",label:null}) ' + selection
    for label, payload in (
            ("field variables", {"query": fields, "operationName": "Fields",
                                 "variables": {"id": "typed", "label": "Second", "models": None}}),
            ("inline literal", {"query": inline})):
        revision = head()
        reply = send(env, "update", payload, revision)
        saved_row = {"revision": str(revision + 1), "provider": {"label": "Second", "models": [{"id": "cli"}]}}
        check(reply == {"data": {"saveProviderInstance": saved_row}}, label, reply)
    check(untouched(env) == others, "typed writes leave other rows and owners alone")

    # One CLI update and one HTTP update race at the same head.
    for round_number in range(4):
        revision = head()
        process, port = env.serve("update", revision)
        barrier = threading.Barrier(2)
        results = {}

        def over_http():
            values = {"instanceId": "typed", "customModels": [f"http-{round_number}"]}
            payload = {"query": SAVE_DOC, "operationName": "Save", "variables": {"input": values}}
            barrier.wait()
            results["http"] = json.loads(env.post(port, json.dumps(payload))[1])

        def over_cli():
            barrier.wait()
            results["cli"] = env.run("update", "typed", "--custom-model", f"cli-{round_number}",
                                     "--expected-revision", str(revision))

        threads = [threading.Thread(target=over_http), threading.Thread(target=over_cli)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(timeout=60)
        env.finish(process)
        http_won = "errors" not in results["http"]
        cli_won = results["cli"].returncode == 0
        check(http_won != cli_won, "one update winner", f"{results['http']} {results['cli'].stderr}")
        check(http_won or results["http"] == FAILED, "stale HTTP update", results["http"])
        check(cli_won or results["cli"].returncode == 3, "stale CLI update", results["cli"].stderr)
        winner = f"{'http' if http_won else 'cli'}-{round_number}"
        check(head() == revision + 1 and [m["id"] for m in env.entry("typed")["custom_models"]] == [winner],
              "only the winner is stored", winner)

    revision = head()
    before = env.database()
    base = {"instanceId": "typed"}
    for extra in ({"account": ""}, {"providerName": "x"}, {"providerProxy": "http://127.0.0.1:9"},
                  {"driver": "codex"}, {"driver": ""}, {"label": "  "}, {"label": "a\nb"}, {"label": "x" * 129},
                  {"apiKeyEnvironment": ""}, {"apiKeyEnvironment": "sk-literal"}, {"customModels": ["ok", ""]},
                  {"customModels": ["ok", None]}, {"customModels": ["d"] * 33}, {"owner": "other"},
                  {"expectedRevision": "0"}, {"instanceId": "absent"}, {"instanceId": "codex"}):
        reply = save(env, "update", {**base, "label": "Refused", **extra}, revision)
        check("errors" in reply and env.database() == before, f"refused update {extra}", reply)
    change = {**base, "label": "Refused"}
    for label, selection in (("late field", "revision provider { nope }"),
                             ("skipped field", "revision provider @skip(if:true) { nope }"),
                             ("missing subselection", "revision provider"),
                             ("unknown fragment", "revision ...absent")):
        query = ("mutation Save($input: SaveProviderInstanceInput!) { saveProviderInstance(input: $input) { "
                 + selection + " } }")
        reply = send(env, "update", {"query": query, "variables": {"input": change}}, revision)
        check("errors" in reply and env.database() == before, f"preflight {label}", reply)
    check(save(env, "update", change, revision - 1) == FAILED, "stale update")
    check(save(env, "add", {**change, "driver": "openai"}, revision) == FAILED, "add never overwrites")
    check(save(env, "remove", change, revision) == FORBIDDEN, "update under a remove grant")
    check(env.database() == before, "refused updates change nothing")

    path = env.root / "dev" / "providers.db"
    current = path.read_bytes()
    connection = sqlite3.connect(path, isolation_level=None)
    for statement in ("BEGIN", "ALTER TABLE registrations RENAME TO previous", LEGACY_REGISTRATIONS,
                      "INSERT INTO registrations SELECT namespace,id,driver,env FROM previous",
                      "DROP TABLE previous", "PRAGMA user_version=1", "COMMIT"):
        connection.execute(statement)
    connection.close()
    check(env.entry("typed") is not None, "the earlier schema stays readable")
    legacy = env.database()
    check(save(env, "update", change, revision) == FAILED and env.database() == legacy, "earlier schema refuses a label")
    reply = save(env, "update", base, revision)
    check("errors" not in reply and head() == revision + 1, "earlier schema ordinary update", reply)
    check(private_row(env, "driver, env") == ("openai", "NOKO_OTHER_NAME"), "earlier schema keeps values")
    path.write_bytes(current)
    env.ok("remove", "typed", "--expected-revision", str(revision))

    removed = env.database()
    check(save(env, "update", base, head()) == FAILED and env.database() == removed, "a missing update creates nothing")
    env.ok("add", "--id", "typed", "--driver", "openai", "--expected-revision", str(head()))
    recreated = env.database()
    check(save(env, "update", {**base, "label": "Replayed"}, revision) == FAILED and env.database() == recreated,
          "a stale update never reaches a recreated entry")
    present = head()
    connection = sqlite3.connect(path)
    connection.execute("UPDATE heads SET revision=9223372036854775807 WHERE namespace='local'")
    connection.commit()
    connection.close()
    exhausted = env.database()
    check(save(env, "update", base, 9223372036854775807) == FAILED and env.database() == exhausted,
          "an exhausted head refuses an update")
    path.write_bytes(recreated)
    env.ok("remove", "typed", "--expected-revision", str(present))


def contention(env):
    revision = env.view()["revision"]
    before = env.database()
    holder = os.open(env.root / "dev", os.O_RDONLY)
    try:
        fcntl.flock(holder, fcntl.LOCK_EX)
        env.refused(1, "busy", "add", "--id", "blocked", "--driver", "codex", "--expected-revision", revision)
        env.refused(1, "busy", "list")
    finally:
        os.close(holder)
    check(env.database() == before and env.view()["revision"] == revision, "a busy profile changes nothing")


def killed_writer(env):
    """SIGKILL a writer at staggered delays. Each reopen is the old state or the whole commit.

    The delays do not prove that any kill lands inside the commit itself.
    """
    for attempt in range(60):
        revision = int(env.view()["revision"])
        ident = f"killed-{attempt}"
        process = subprocess.Popen([env.bin, "provider", "add", "--id", ident, "--driver", "codex",
                                    "--custom-model", "k", "--expected-revision", str(revision), *env.loc()],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env.env, cwd=env.base)
        time.sleep(attempt * 0.0005)
        process.kill()
        process.wait()
        after = env.view()
        found = [p for p in after["providers"] if p["id"] == ident]
        check(int(after["revision"]) == revision + len(found), "killed writer is atomic", ident)
        if found:
            check([m["id"] for m in found[0]["custom_models"]] == ["k"], "committed rows are complete", ident)
            env.ok("remove", ident, "--expected-revision", after["revision"])


def races(env):
    for round_number in range(8):
        revision = int(env.view()["revision"])
        ident = f"race-{round_number}"
        process, port = env.serve("add", revision)
        barrier = threading.Barrier(2)
        results = {}

        def over_http():
            query = (f'mutation {{ saveProviderInstance(input:{{instanceId:"{ident}-http",driver:"codex"}}) '
                     '{ revision } }')
            barrier.wait()
            results["http"] = json.loads(env.post(port, json.dumps({"query": query}))[1])

        def over_cli():
            barrier.wait()
            results["cli"] = env.run("add", "--id", f"{ident}-cli", "--driver", "codex",
                                     "--expected-revision", str(revision))

        threads = [threading.Thread(target=over_http), threading.Thread(target=over_cli)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(timeout=60)
        env.finish(process)
        http_won = "errors" not in results["http"]
        cli_won = results["cli"].returncode == 0
        check(http_won != cli_won, "one winner", f"{results['http']} {results['cli'].stderr}")
        if not cli_won:
            check(results["cli"].returncode == 3, "stale CLI loser", results["cli"].stderr)
        if not http_won:
            check(results["http"] == FAILED, "stale HTTP loser", results["http"])
        ids = [p["id"] for p in env.view()["providers"]]
        check(int(env.view()["revision"]) == revision + 1, "one advance")
        check((f"{ident}-http" in ids) == http_won and (f"{ident}-cli" in ids) == cli_won, "no lost or extra row")


def unsafe(env):
    path = env.root / "dev" / "providers.db"
    os.chmod(path, 0o644)
    env.refused(1, "unsafe", "list")
    os.chmod(path, 0o600)
    good = path.read_bytes()
    path.write_bytes(b"not a database " * 300)
    env.refused(1, "invalid", "list")
    env.refused(1, "invalid", "add", "--id", "z", "--driver", "codex", "--expected-revision", "0")
    path.write_bytes(good)
    env.view()
    for label, statement in (("head count", "UPDATE heads SET registrations=registrations+1"),
                             ("model position", "UPDATE models SET position=position+100"),
                             ("unknown driver", "UPDATE registrations SET driver='cursor'"),
                             ("observation state", "UPDATE observations SET state=9"),
                             ("foreign table", "CREATE TABLE extra (x)")):
        connection = sqlite3.connect(path)
        changed = connection.execute(statement).rowcount
        connection.commit()
        connection.close()
        check(changed != 0, f"tamper applies: {label}")
        env.refused(1, "invalid", "list")
        path.write_bytes(good)
    env.view()


def main():
    work = pathlib.Path(sys.argv[1]).resolve()
    work.mkdir(mode=0o700, parents=True, exist_ok=True)
    for index, binary in enumerate(sys.argv[2:]):
        env = Env(work, str(pathlib.Path(binary).resolve()), f"mode{index}")
        for scenario in (contract, observations, privacy, loopback, requests, typed, races, contention, killed_writer,
                         unsafe):
            scenario(env)
        print(f"ok: scenarios finished for {binary}" if not failures else f"failures so far: {len(failures)}")
    print(f"checked={checked} failures={len(failures)}")
    sys.exit(1 if failures or len(sys.argv) < 3 else 0)


main()
