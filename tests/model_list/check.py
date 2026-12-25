"""Drive built noko executables through `noko model` and its local peers.

usage: check.py WORK_DIR NOKO CONSUMER [NOKO CONSUMER...]

Each mode (checked and optimized) runs offline with a synthetic private HOME,
trapping PATH executables, a trapping proxy listener and its own profile root
inside WORK_DIR. The executable, the loopback `modelCatalog` query and a public
store consumer read the same private profile. Expectations are computed here.
A failure prints evidence and exits 1.
"""
import fcntl
import http.client
import json
import os
import pathlib
import socket
import sqlite3
import subprocess
import sys

SECRET = "sk-SENTINEL-model-list-secret-0123456789"
TOKEN = "0123456789abcdef" * 4
CANARY = "canary-argument-value"
CANONICAL = ["claude-code", "codex", "cursor-acp", "kiro-acp", "muse-acp", "opencode-acp", "pi-rpc",
             "antigravity", "openai", "anthropic", "gemini", "openrouter", "typesafe"]
WIRE = {"openai": "open-ai", "openrouter": "open-router", "typesafe": "type-safe"}
EFFORT_BACKENDS = {"codex", "openai", "antigravity"}
TRAPS = ["claude", "codex", "cursor-agent", "kiro", "muse", "opencode", "pi", "agy", "sh", "git", "curl"]
CATALOG_QUERY = "{ modelCatalog%s { providers { instanceId driver availability models { id sources reasoningEfforts } } } }"
failures = []
checked = 0


def check(cond, what, detail=""):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what} {detail}")


def strict_json(text):
    def pairs(items):
        keys = [k for k, _ in items]
        check(len(keys) == len(set(keys)), "no duplicate JSON keys", keys)
        return dict(items)

    return json.loads(text, object_pairs_hook=pairs)


# Route order of the models file.
DEFAULTS = {"claude-code": "fake-claude-default", "codex": "fake-codex-default", "antigravity": "fake-agy-default"}


def compact(value, **options):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False, **options) + "\n"


def as_text(entry):
    lines = [f"backend: {entry['backend']}", f"id: {entry['id']}", f"label: {entry['label']}", "options:",
             "reasoning_efforts:"]
    lines += [f"  {effort}" for effort in entry["reasoning_efforts"]]
    lines.append("sources:")
    lines += [f"  {source}" for source in entry["sources"]]
    return "".join(line + "\n" for line in lines)


class Env:
    def __init__(self, work, binary, consumer, label):
        self.bin = binary
        self.consumer_bin = consumer
        self.base = pathlib.Path(work) / label
        self.base.mkdir(mode=0o700)
        self.home = self.base / "home dir"
        self.home.mkdir(mode=0o700)
        # The default profile refuses a HOME that is not canonical.
        self.home = pathlib.Path(os.path.realpath(self.home))
        self.root = self.base / "zone cfg"
        self.root.mkdir(mode=0o700)
        os.chmod(self.root, 0o700)
        self.root = pathlib.Path(os.path.realpath(self.root))
        self.traps = self.base / "traps"
        self.traps.mkdir(mode=0o700)
        self.marker = self.base / "trap-ran"
        for name in TRAPS:
            script = self.traps / name
            script.write_text(f'#!/bin/sh\n: > "{self.marker}"\nexit 97\n')
            os.chmod(script, 0o700)
        self.proxy = socket.socket()
        self.proxy.bind(("127.0.0.1", 0))
        self.proxy.listen(8)
        self.proxy.setblocking(False)
        address = f"http://127.0.0.1:{self.proxy.getsockname()[1]}"
        # The defaults are the user's own, from the private models file. Names are invented.
        config = self.home / ".noko" / "nokoapp"
        config.mkdir(mode=0o700, parents=True)
        os.chmod(self.home / ".noko", 0o700)
        os.chmod(config, 0o700)
        self.models_file = config / "models.conf"
        self.models_bytes = ("format=noko-models-1\nrevision=1\n" + "".join(
            f"route={route}\nuser={model}\n" for route, model in DEFAULTS.items())).encode()
        self.models_file.write_bytes(self.models_bytes)
        os.chmod(self.models_file, 0o600)
        self.env = {"PATH": str(self.traps), "HOME": str(self.home), "XDG_CONFIG_HOME": str(self.home / "xdg"),
                    "OPENAI_API_KEY": SECRET, "ANTHROPIC_API_KEY": SECRET, "http_proxy": address,
                    "https_proxy": address, "HTTP_PROXY": address, "HTTPS_PROXY": address}
        for name in ("dev", "second", "third"):
            result = self.raw("config", "init", *self.loc(name))
            check(result.returncode == 0, "profile init", result.stderr)

    def close(self):
        try:
            connection, _ = self.proxy.accept()
            connection.close()
            check(False, "no proxy connection")
        except BlockingIOError:
            check(True, "no proxy connection")
        self.proxy.close()
        check(not self.marker.exists(), "no trapped executable ran")
        written = sorted(str(p.relative_to(self.home)) for p in self.home.rglob("*"))
        check(written == [".noko", ".noko/nokoapp", ".noko/nokoapp/models.conf"]
              and self.models_file.read_bytes() == self.models_bytes, "nothing written under HOME", written)

    def loc(self, name="dev", actor=None):
        base = ["--profile-dir", str(self.root), "--profile", name]
        return base + (["--actor", actor] if actor is not None else [])

    def raw(self, *args):
        result = subprocess.run([self.bin, *args], capture_output=True, timeout=60, env=self.env, cwd=self.base)
        for channel in (result.stdout, result.stderr):
            check(SECRET.encode() not in channel and TOKEN.encode() not in channel, "no secret on a channel", args)
        result.stdout, result.stderr = result.stdout.decode(), result.stderr.decode()
        return result

    def model(self, *args, name="dev", actor=None):
        extra = self.loc(name, actor) if name else []
        return self.raw("model", *args, *extra)

    def ok(self, *args, **kw):
        result = self.model(*args, **kw)
        check(result.returncode == 0 and result.stderr == "", f"success {args}", f"{result.returncode} {result.stderr!r}")
        return result.stdout

    def refused(self, code, diagnostic, *args, **kw):
        result = self.model(*args, **kw)
        check(result.returncode == code and result.stdout == "" and result.stderr == f"noko: error: model: {diagnostic}\n",
              f"refusal {diagnostic} {args}", f"{result.returncode} {result.stdout!r} {result.stderr!r}")

    def provider(self, *args, name="dev", actor=None):
        return self.raw("provider", *args, *self.loc(name, actor))

    def revision(self, name="dev", actor=None):
        return int(json.loads(self.provider("list", "--output", "json", name=name, actor=actor).stdout)["revision"])

    def write(self, *args, name="dev", actor=None):
        result = self.provider(*args, "--expected-revision", str(self.revision(name, actor)), name=name, actor=actor)
        check(result.returncode == 0, f"write {args}", result.stderr)

    def add(self, ident, driver, models, **kw):
        flags = [part for model in models for part in ("--custom-model", model)]
        self.write("add", "--id", ident, "--driver", driver, *flags, **kw)

    def database(self, name="dev"):
        path = self.root / name / "providers.db"
        return path.read_bytes() if path.exists() else None

    def consumer(self, name="dev", actor="local", provider=None):
        args = [self.consumer_bin, str(self.root), name, actor] + ([provider] if provider else [])
        result = subprocess.run(args, capture_output=True, timeout=60, env=self.env, cwd=self.base)
        check(result.returncode == 0 and result.stderr == b"", "store consumer", result.stderr)
        return result.stdout.decode()

    def serve(self, operation, expected=None, name="dev", actor=None):
        args = [self.bin, "provider", "serve", "--once", "--operation", operation, *self.loc(name, actor)]
        if expected is not None:
            args += ["--expected-revision", str(expected)]
        process = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   text=True, env=self.env, cwd=self.base)
        process.stdin.write(TOKEN + "\n")
        process.stdin.close()
        line = process.stdout.readline().strip()
        check(line.startswith("http://127.0.0.1:") and line.endswith("/graphql"), "announcement", line)
        return process, int(line.split(":")[2].split("/")[0])

    def graphql(self, operation, query, expected=None, token=TOKEN, **kw):
        process, port = self.serve(operation, expected, **kw)
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
        try:
            headers = {"Content-Type": "application/json"}
            if token:
                headers["Authorization"] = f"Bearer {token}"
            connection.request("POST", "/graphql", body=json.dumps({"query": query}), headers=headers)
            response = connection.getresponse()
            status, text = response.status, response.read().decode()
        finally:
            connection.close()
            try:
                process.wait(timeout=70)
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait()
                process.stdout.close()
                process.stderr.close()
        check(SECRET not in text and TOKEN not in text and str(self.root) not in text, "response is redacted")
        return status, text


class Expected:
    """Independent model of the legacy catalog. registrations: id -> (driver, models)."""

    def __init__(self, defaults):
        self.defaults = defaults  # driver -> (model, effort list)

    def rows(self, registrations, driver=None):
        rows = []
        for backend in sorted(CANONICAL):
            if driver and backend != driver:
                continue
            default = self.defaults.get(backend)
            declared = {m for d, models in registrations.values() if d == backend for m in models}
            ids = declared | ({default[0]} if default else set())
            for ident in sorted(ids, key=str.encode):
                sources = (["Default"] if default and ident == default[0] else []) + (["Custom"] if ident in declared else [])
                efforts = default[1] if sources == ["Default"] and backend in EFFORT_BACKENDS else []
                rows.append({"id": ident, "label": ident, "backend": WIRE.get(backend, backend),
                             "reasoning_efforts": efforts, "options": {}, "sources": sources})
        return rows


def defaults_of(env):
    """Current defaults, read from the provider projection of an untouched profile."""
    listed = json.loads(env.provider("list", "--output", "json", name="third").stdout)
    found = {}
    for provider in listed["providers"]:
        for model in provider["models"]:
            found[provider["driver"]] = (model["id"], model["reasoning_efforts"])
    check(sorted(found) == ["antigravity", "claude-code", "codex"], "drivers with a default", sorted(found))
    check({driver: model for driver, (model, _) in found.items()} == DEFAULTS, "the configured defaults", found)
    return found


def compare(env, want, registrations, what, name="dev", actor=None):
    """The executable, the store consumer and modelCatalog agree at one head."""
    before = env.database(name)
    rows = want.rows(registrations)
    listed = env.ok("list", "--output", "json", name=name, actor=actor)
    check(listed == compact({"models": rows}, sort_keys=True), f"{what}: list bytes", listed)
    strict_json(listed)
    check(env.consumer(name, actor or "local") == listed, f"{what}: consumer bytes")
    text = env.ok("list", name=name, actor=actor)
    check(text == "".join(as_text(row) + "\n" for row in rows), f"{what}: list text", text)

    status, body = env.graphql("list", CATALOG_QUERY % "", name=name, actor=actor)
    check(status == 200, f"{what}: modelCatalog status", status)
    views = strict_json(body)["data"]["modelCatalog"]["providers"]
    ids = [view["instanceId"] for view in views]
    check(ids == CANONICAL + sorted(registrations), f"{what}: view order", ids)
    union = {}
    for view in views:
        own = registrations.get(view["instanceId"])
        default = want.defaults.get(view["driver"])
        wanted = ([default[0]] if default else []) + [m for m in dict.fromkeys(own[1] if own else [])
                                                      if not default or m != default[0]]
        check([m["id"] for m in view["models"]] == wanted, f"{what}: no sibling row {view['instanceId']}", view)
        for model in view["models"]:
            union.setdefault((WIRE.get(view["driver"], view["driver"]), model["id"]), set()).update(model["sources"])
            if "default" in model["sources"]:
                check(model["reasoningEfforts"] == default[1], f"{what}: trusted capability", model)
    check(union == {(r["backend"], r["id"]): {s.lower() for s in r["sources"]} for r in rows},
          f"{what}: modelCatalog union", union)

    for ident, (driver, _) in registrations.items():
        by_driver = env.ok("list", "--provider", driver, "--output", "json", name=name, actor=actor)
        by_instance = env.ok("list", "--output", "json", "--provider", ident, name=name, actor=actor)
        check(by_driver == by_instance == compact({"models": want.rows(registrations, driver)}, sort_keys=True),
              f"{what}: filter {ident}", by_instance)
        check(env.consumer(name, actor or "local", ident) == by_instance, f"{what}: consumer filter {ident}")
    for ident in sorted({row["id"] for row in rows}):
        first = next(row for row in rows if row["id"] == ident)
        shown = env.ok("show", ident, "--output", "json", name=name, actor=actor)
        check(shown == compact(first), f"{what}: show bytes {ident}", shown)
        check(env.ok("show", "--output", "text", ident, name=name, actor=actor) == as_text(first), f"{what}: show text")
    check(env.database(name) == before, f"{what}: reads change nothing")
    return listed


def anonymous(env, want):
    listed = env.ok("list", "--output", "json", name=None)
    check(listed == compact({"models": want.rows({})}, sort_keys=True), "anonymous list", listed)
    models = strict_json(listed)["models"]
    check(models and all(isinstance(m["id"], str) for m in models), "nonempty string IDs")
    check(env.ok("list", "--output=json", name=None) == listed, "attached value form")
    text = env.ok("list", "--output", "text", name=None)
    check("id:" in text and not text.lstrip().startswith("["), "readable text", text)
    result = env.model("list", "--output", "text", "--output", "json", name=None)
    check(result.returncode == 2 and result.stdout == "" and result.stderr != "", "repeated output")
    env.refused(1, "model_unknown", "show", "unknown-fixture-model", name=None)
    env.refused(1, "model_unknown", "show", "", name=None)
    env.refused(1, "provider_unknown", "list", "--provider", "fixture", name=None)
    check(env.ok("list", "--provider", "openai", "--output", "json", name=None) == '{"models":[]}\n', "empty array")
    check(env.ok("list", "--provider", "openai", name=None) == "", "empty text")


def grammar(env):
    pair = env.loc("dev")
    bad = [
        [], ["lists"], ["--output", "json", "list"], ["list", CANARY], ["show"], ["show", "a", "b"],
        ["list", "--scope", "local"], ["list", "--all-remotes"], ["list", "--remote", "local"], ["list", "--host", CANARY],
        ["list", "--id", CANARY], ["show", "a", "--provider", "codex"], ["list", "--driver", "codex"],
        ["list", "--custom-model", CANARY], ["list", "--clear-custom-models"], ["list", "-o", "json"], ["list", "--"],
        ["list", "--output"], ["list", "--output", "yaml"], ["list", "--output="], ["list", "--provider"],
        ["list", "--provider", "--output", "json"], ["list", "--provider", "codex", "--provider", "codex"],
        ["list", "--profile-dir", str(env.root)], ["list", "--profile", "dev"], ["list", "--actor", "local"],
        ["list", *pair, "--profile", "dev"], ["list", *pair, "--profile-dir", str(env.root)],
        ["list", *pair, "--actor", "local", "--actor", "local"], ["list", *pair, "--actor"],
        ["list", "--profile-dir"], ["list", "--profile"], ["list", "--profile", "--profile-dir", str(env.root)],
        ["show", "a", "--output", "json", "--output", "text"], ["show", "a", "--actor", "local"],
        ["show", "a", "--scope", "local"], ["show", "a", "--all-remotes"], ["show", "--", "a"], ["show", "-x"],
    ]
    for args in (["--help"], ["-h"], ["list", "--help"], ["refresh", "--help"], ["default", "set", "-h"]):
        result = env.raw("model", *args)
        check(result.returncode == 0 and result.stderr == "" and result.stdout.startswith("usage: noko model"),
              f"help {args}", f"{result.returncode} {result.stderr!r}")
    for args in bad:
        result = env.raw("model", *args)
        check(result.returncode == 2 and result.stdout == "" and result.stderr.startswith("noko: error: usage")
              and CANARY not in result.stderr, f"usage {args}", f"{result.returncode} {result.stderr!r}")
    for value in ("", "Canary", "../x", "a b"):
        env.refused(2, "provider_instance_invalid", "list", "--provider", value)
    for actor in ("", "Upper", "../x", "a" * 33):
        env.refused(2, "bad_value", "list", actor=actor)
        env.refused(2, "bad_value", "show", "a", actor=actor)
    result = env.raw("model", "list", "--profile-dir", "relative", "--profile", "dev")
    check(result.returncode == 2 and result.stdout == "", "relative root", result.stderr)
    result = env.raw("model", "list", "--profile-dir", str(env.root), "--profile", "")
    check(result.returncode == 2 and result.stdout == "", "empty profile", result.stderr)
    check(env.database() is None, "refused and empty reads create nothing")
    result = env.model("list", name="absent")
    check(result.returncode == 1 and result.stdout == "" and result.stderr.startswith("noko: error: model: "),
          "a named missing profile is never downgraded", result.stderr)


def lifecycle(env, want):
    codex = want.defaults["codex"][0]
    state = {}
    start = compare(env, want, state, "absent database")
    check(env.database() is None, "no database after reads")

    env.add("fixture", "codex", ["z", "a", "z", codex])
    state["fixture"] = ("codex", ["z", "a", codex])
    compare(env, want, state, "first registration")
    # Typed partial updates through the loopback host. A label never enters the legacy rows.
    for values, models in (('label:"Shown"', ["z", "a", codex]), ('customModels:["y","q","y"]', ["y", "q"]),
                           (f'customModels:["z","a","{codex}"]', ["z", "a", codex])):
        query = ('mutation { saveProviderInstance(input:{instanceId:"fixture",%s}) '
                 '{ provider { label } } }' % values)
        status, body = env.graphql("update", query, env.revision())
        check(status == 200 and strict_json(body) == {"data": {"saveProviderInstance": {"provider": {"label": "Shown"}}}},
              f"typed update {values}", body)
        state["fixture"] = ("codex", models)
        compare(env, want, state, f"typed update {values}")
    env.add("sibling", "codex", ["b", "é\"q"])
    state["sibling"] = ("codex", ["b", "é\"q"])
    env.add("other", "antigravity", ["a"])
    state["other"] = ("antigravity", ["a"])
    env.add("wire", "openrouter", ["a"])
    state["wire"] = ("openrouter", ["a"])
    env.add("open", "opencode-acp", ["a"])
    state["open"] = ("opencode-acp", ["a"])
    full = compare(env, want, state, "collisions")
    first = strict_json(env.ok("show", "a", "--output", "json"))
    check(first["backend"] == "antigravity", "first match in canonical backend order", first)
    overlap = strict_json(env.ok("show", codex, "--output", "json"))
    check(overlap["sources"] == ["Default", "Custom"] and overlap["reasoning_efforts"] == [], "custom winner", overlap)
    # Every built-in filter, including drivers with no registration or no row.
    for driver in CANONICAL:
        selected = env.ok("list", "--provider", driver, "--output", "json")
        check(selected == compact({"models": want.rows(state, driver)}, sort_keys=True), f"built-in filter {driver}",
              selected)
        check(env.consumer("dev", "local", driver) == selected, f"consumer built-in filter {driver}")

    for ident in reversed(list(state)):
        env.add(ident, *state[ident], name="second")
    check(env.ok("list", "--output", "json", name="second") == full, "insertion order does not matter")
    check(env.ok("list", "--output", "json") == full, "restart reads the same bytes")

    revision = env.revision()
    before = env.database()
    stale = env.provider("remove", "fixture", "--expected-revision", str(revision - 1))
    check(stale.returncode == 3 and env.database() == before, "stale write changes nothing", stale.stderr)

    (env.root / "dev" / "provider-observations").write_text("local fixture codex unavailable\n")
    os.chmod(env.root / "dev" / "provider-observations", 0o600)
    env.write("refresh", "fixture")
    check(env.ok("list", "--output", "json") == full, "status never enters legacy JSON")
    status, body = env.graphql("list", CATALOG_QUERY % '(providerInstanceId:"fixture")')
    view = strict_json(body)["data"]["modelCatalog"]["providers"]
    check(status == 200 and len(view) == 1 and view[0]["availability"] == "unavailable", "unavailable stays visible", body)
    check([m["id"] for m in view[0]["models"]] == [codex, "z", "a"], "declarations while unavailable", body)

    env.write("update", "fixture", "--custom-model", "y")
    state["fixture"] = ("codex", ["y"])
    compare(env, want, state, "replaced declarations")
    status, body = env.graphql("list", CATALOG_QUERY % '(providerInstanceId:"fixture")')
    check(strict_json(body)["data"]["modelCatalog"]["providers"][0]["availability"] is None, "obsolete report dropped", body)

    env.write("remove", "fixture")
    del state["fixture"]
    compare(env, want, state, "removed with siblings")
    env.refused(1, "provider_unknown", "list", "--provider", "fixture")
    env.add("fixture", "codex", [])
    state["fixture"] = ("codex", [])
    compare(env, want, state, "re-added")
    status, body = env.graphql("list", CATALOG_QUERY % '(providerInstanceId:"fixture")')
    check(strict_json(body)["data"]["modelCatalog"]["providers"][0]["availability"] is None, "no old report", body)

    for ident in list(state):
        env.write("remove", ident)
    check(env.ok("list", "--output", "json") == start, "defaults restored")
    status, body = env.graphql("list", CATALOG_QUERY % '(providerInstanceId:"fixture")')
    check(strict_json(body) == {"data": {"modelCatalog": {"providers": []}}}, "unknown instance is empty", body)
    status, body = env.graphql("list", CATALOG_QUERY % '(providerInstanceId:"")')
    check("errors" in strict_json(body), "empty instance fails", body)
    for value in ("cursor", "cursor-api", "open-ai"):
        env.refused(1, "provider_unknown", "list", "--provider", value)


def actors(env, want):
    env.add("mine", "codex", ["canary-local-owner"], name="second", actor="local")
    env.add("mine", "codex", ["canary-other-owner"], name="second", actor="other")
    local = env.ok("list", "--output", "json", name="second")
    check(local == env.ok("list", "--output", "json", name="second", actor="local"), "omitted actor is local")
    other = env.ok("list", "--output", "json", name="second", actor="other")
    check("canary-other-owner" not in local and "canary-local-owner" not in other, "no rows cross owners")
    check("canary" not in env.ok("list", "--output", "json"), "profiles are isolated")
    check(env.consumer("second", "other") == other, "consumer actor")
    status, body = env.graphql("list", CATALOG_QUERY % "", name="second", actor="other")
    check(status == 200 and "canary-other-owner" in body and "canary-local-owner" not in body, "served actor", body)
    env.refused(1, "model_unknown", "show", "canary-other-owner", name="second")


def refusals(env):
    before = env.database("second")
    for extra in ("disabled:true", 'reportedModels:["x"]', 'manifestModels:["x"]'):
        query = ('mutation { saveProviderInstance(input:{instanceId:"x",driver:"codex",%s}) { revision } }' % extra)
        status, body = env.graphql("add", query, env.revision("second"), name="second")
        check("errors" in strict_json(body) and env.database("second") == before, f"unsupported {extra}", body)
    status, body = env.graphql("list", CATALOG_QUERY % "", token=None, name="second")
    check(status == 401 and "canary" not in body, "anonymous HTTP", status)
    status, body = env.graphql("show", CATALOG_QUERY % "", name="second")
    check("errors" in strict_json(body) and "canary" not in body, "one-shot read grant", body)

    read, write = os.pipe()
    os.close(read)
    try:
        broken = subprocess.run([env.bin, "model", "list", *env.loc("second")], stdout=write, stderr=subprocess.PIPE,
                                timeout=60, env=env.env, cwd=env.base)
    finally:
        os.close(write)
    check(broken.returncode == 1 and broken.stderr == b"noko: error: writing the result failed\n",
          "broken output", f"{broken.returncode} {broken.stderr!r}")

    holder = os.open(env.root / "second", os.O_RDONLY)
    try:
        fcntl.flock(holder, fcntl.LOCK_EX)
        env.refused(1, "busy", "list", name="second")
    finally:
        os.close(holder)

    path = env.root / "second" / "providers.db"
    good = path.read_bytes()
    os.chmod(path, 0o644)
    env.refused(1, "unsafe", "list", name="second")
    os.chmod(path, 0o600)
    path.write_bytes(b"not a database " * 300)
    env.refused(1, "invalid", "list", name="second")
    env.refused(1, "invalid", "show", "a", name="second")
    path.write_bytes(good)
    for statement in ("UPDATE heads SET models=models+1", "UPDATE registrations SET driver='cursor'"):
        connection = sqlite3.connect(path)
        changed = connection.execute(statement).rowcount
        connection.commit()
        connection.close()
        check(changed != 0, f"tamper applies: {statement}")
        env.refused(1, "invalid", "list", name="second")
        path.write_bytes(good)
    env.ok("list", name="second")


def main():
    work = pathlib.Path(sys.argv[1]).resolve()
    work.mkdir(mode=0o700, parents=True, exist_ok=True)
    binaries = [str(pathlib.Path(a).resolve()) for a in sys.argv[2:]]
    if not binaries or len(binaries) % 2:
        sys.exit("usage: check.py WORK_DIR NOKO CONSUMER [NOKO CONSUMER...]")
    for index in range(0, len(binaries), 2):
        env = Env(work, binaries[index], binaries[index + 1], f"mode{index // 2}")
        try:
            want = Expected(defaults_of(env))
            anonymous(env, want)
            grammar(env)
            lifecycle(env, want)
            actors(env, want)
            refusals(env)
        finally:
            env.close()
        print(f"ok: scenarios finished for {binaries[index]}" if not failures else f"failures so far: {len(failures)}")
    print(f"checked={checked} failures={len(failures)}")
    sys.exit(1 if failures else 0)


main()
