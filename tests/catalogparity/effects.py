"""Offline connector-effects acceptance against a shipped noko and the Web TLS fixture driver.

Usage: python3 -B tests/catalogparity/effects.py NOKO WEB_FIXTURE_DRIVER [RELEASE_NOKO]
Each invocation owns and reaps its processes. The catalog commands run with the
network, private fixture reads, process creation and writes blocked. The real
server may accept one IPv4 loopback connection. The Web driver substitutes only
a pinned fixture transport and a synthetic model responder.
"""
import hashlib
import http.client
import json
import os
from pathlib import Path
import pwd
import re
import secrets
import select
import socket
import subprocess
import sys
import tempfile

TESTS = Path(__file__).resolve().parents[1]
# Both fixture folders contain check.py. The web driver registers web_fetch_check.
sys.path[:0] = [str(TESTS / "web_fetch"), str(TESTS / "service_manifest")]
import process_check as manifest
import check as web_fixture
import collection
import strategies

# Independent expectations from the documented CLI boundaries and registry contracts.
# Each child has its own effect and grant list, including the three local-only reads/stops.
DIRECT = ("direct", "read_private", ("Read_Private_Directory",), "cli_only")
ACTIVATED = ("activated", "read_private", ("Read_Private_Directory",), "activation_required")
PUBLIC = ("public_web",)
MUTATE = ("web_mutate",)
SAVE = ("public_web", "web_strategy_local")
MODEL = ("public_web", "web_model_input")
APPROVAL = "separate_approval_required"

MATRIX = {
    "marketing": [],
    "noko.document.convert": [DIRECT, ACTIVATED],
    "noko.document.detect": [DIRECT, ACTIVATED],
    "noko.pdf.info": [("direct", "read_private", (), "cli_only"), ACTIVATED],
    "web.collect": [
        ("collect", "read_public_write_local", PUBLIC, "cli_only"),
        ("read", "read_local", (), "cli_only"),
        ("stop", "write_local", (), "cli_only"),
    ],
    "web.feed": [("feed", "read_public", PUBLIC, "cli_only")],
    "web.fetch": [("fetch", "read_public", PUBLIC, "cli_only")],
    "web.rest_delete": [("delete", "delete_remote", MUTATE, APPROVAL)],
    "web.rest_get": [("get", "read_public", PUBLIC, "cli_only")],
    "web.rest_write": [(verb, "write_remote", MUTATE, APPROVAL) for verb in ("post", "put", "patch")],
    "web.strategy_model": [
        ("learn", "send_model", MODEL + ("web_strategy_local",), APPROVAL),
        ("update", "send_model", MODEL + ("web_strategy_local",), APPROVAL),
        ("apply", "send_model", MODEL, APPROVAL),
    ],
    "web.strategy_read": [("show", "read_local", (), "cli_only"), ("apply", "read_public", PUBLIC, "cli_only")],
    "web.strategy_save": [(act, "read_public_write_local", SAVE, "cli_only") for act in ("learn", "update")],
}
GOOGLE_SERVICE_OPERATIONS = """
projects.list projects.get services.list services.get keys.list keys.get iam.test quotas.list overrides.list
services.enable overrides.create overrides.update overrides.delete keys.create keys.restrict projects.delete
projects.restore keys.delete keys.restore billing.get billing.link billing.unlink
""".split()
PRIVATE = {"noko.document.detect", "noko.document.convert", "noko.pdf.info"}
LIMITS = "urlBytes keyBytes bodyBytes responseBytes charsMax redirectsMax timeoutSeconds modelInputBytes modelAnswerBytes filesMax inputBytes inputRelease1Bytes inputRelease2Bytes"
FIELDS = (
    "schema profile scopes platform rows { id version family visibilityScopes serviceInvocation reason "
    "operations { id cli input output effect requiredGrants persistence requirements platforms routeSupported reason "
    f"limits {{ {LIMITS} }} }} }}"
)


def equal(got, want, label):
    if got != want:
        raise AssertionError(f"{label}: got {got!r}, expected {want!r}")


def require(condition, label):
    if not condition:
        raise AssertionError(label)


def private_dir(path):
    path.mkdir(mode=0o700)
    return path


def state(path):
    result = {}
    for item in sorted(path.rglob("*")):
        st = item.lstat()
        data = hashlib.sha256(item.read_bytes()).hexdigest() if item.is_file() else None
        result[str(item.relative_to(path))] = (st.st_dev, st.st_ino, st.st_mode, st.st_mtime_ns, st.st_ctime_ns, data)
    return result


class Local:
    def __init__(self, binary, directory):
        self.binary = binary
        self.directory = private_dir(directory)
        self.home = private_dir(directory / "home")
        self.root = private_dir(directory / "effects-root")
        self.cwd = private_dir(directory / "cwd")
        self.old_root = directory / "manifest-root"
        manifest.MARKER = str(directory / "unexpected-start")
        manifest.base_fx().render(str(self.old_root))
        self.document = self.root / "document.csv"
        self.document.write_text("private,fixture\n", encoding="ascii")
        self.document.chmod(0o600)
        (self.root / "index.json").write_text("malformed service index must be irrelevant", encoding="ascii")
        credential = self.home / "synthetic-credential"
        credential.write_text("fixture-only", encoding="ascii")
        (self.home / ".noko-web-approvals").mkdir(mode=0o700)
        (self.home / ".noko-web-approvals" / "unconsumed").write_text("fixture-only", encoding="ascii")
        self.env = {"HOME": str(self.home), "TMPDIR": str(self.cwd), "TMP": str(self.cwd),
                    "TEMP": str(self.cwd), "PATH": "/usr/bin:/bin"}

    def profile(self, serve, old=False, document=False, home=None):
        account = Path(pwd.getpwuid(os.geteuid()).pw_dir)
        paths = [home or self.home, self.root / "index.json",
                 account / ".noko", account / "Library/Keychains", "/Library/Keychains"]
        if not document:
            paths.append(self.document)
        rules = [
            "(version 1)", "(allow default)", "(deny network*)", "(deny file-write*)",
            "(deny process-fork)", "(deny process-exec)",
            f"(allow process-exec (literal {json.dumps(str(self.binary))}))",
            "(deny file-read* " + " ".join(f"(subpath {json.dumps(str(p))})" for p in paths) + ")",
            '(deny mach-lookup (global-name "com.apple.securityd") (global-name "com.apple.securityd.xpc")'
            ' (global-name "com.apple.secd") (global-name "com.apple.mDNSResponder"))',
        ]
        if serve:
            rules += ['(allow network-bind (local tcp "localhost:*"))',
                      '(allow network-inbound (local tcp "localhost:*"))']
        # The preservation check reads the old fixture's declarations. Effects
        # can use that same root with every source document blocked.
        if not old:
            roots = (self.old_root / "index.json", self.old_root / "host-pins.json")
            rules.append("(deny file-read* " + " ".join(f"(literal {json.dumps(str(p))})" for p in roots) + ")")
        return "\n".join(rules)

    def argv(self, args, serve=False, old=False, document=False, home=None):
        return ["/usr/bin/sandbox-exec", "-p", self.profile(serve, old, document, home),
                str(self.binary), *map(str, args)]

    def cli(self, *args, rc=0, document=False, home=None, expected_error=None):
        env = {**self.env, "HOME": str(home)} if home is not None else self.env
        p = subprocess.run(self.argv(args, document=document, home=home), cwd=self.cwd, env=env, input=b"",
                           capture_output=True, timeout=10)
        equal(p.returncode, rc, f"{args} exit, stderr {p.stderr!r}")
        if rc:
            equal(p.stdout, b"", f"{args} refused without stdout")
            if expected_error is not None:
                equal(p.stderr, expected_error, f"{args} usage")
            require(p.stderr.startswith((b"usage:", b"noko:")) or p.stderr == b"", f"{args} unexpected error")
        else:
            equal(p.stderr, b"", f"{args} stderr")
        return p.stdout

    def effects(self, profile="reader", *flags):
        return json.loads(self.cli("service", "effects", "--profile", profile, *flags))

    def graph(self, body, profile="reader", *, old=False, root=None, header=None, method="POST", status=None):
        token = secrets.token_hex(32)
        args = ["service", "serve", "--once", "--root", root or (self.old_root if old else self.root), "--profile", profile]
        if not old:
            args += ["--effects"]
        p = subprocess.Popen(self.argv(args, serve=True, old=old), cwd=self.cwd, env=self.env,
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        conn = None
        try:
            p.stdin.write(token.encode("ascii") + b"\n")
            p.stdin.close()
            require(select.select([p.stdout], [], [], 7)[0], "missing service announcement")
            line = p.stdout.readline(128).decode("ascii")
            match = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", line)
            require(match is not None, "effects listener did not announce an IPv4 loopback URL")
            port = int(match.group(1))
            host = f"127.0.0.1:{port}"
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=4)
            wire = body if isinstance(body, bytes) else json.dumps(body, separators=(",", ":")).encode()
            fields = {"Host": host, "Origin": "http://" + host, "Content-Type": "application/json",
                      "Authorization": f"Bearer {token}", "Connection": "close"}
            if header:
                fields.update(header)
            conn.request(method, "/graphql", wire, fields)
            reply = conn.getresponse()
            raw = reply.read(256 * 1024 + 1)
            require(0 < len(raw) <= 256 * 1024, "invalid response length")
            if status is not None:
                equal(reply.status, status, "HTTP refusal or success")
            equal(p.wait(timeout=7), 0 if reply.status == 200 else 1, "one-request process exit")
            equal(p.stdout.read(), b"", "extra service stdout")
            equal(p.stderr.read(), b"", "service stderr")
            require(token.encode() not in raw and b"fixture-only" not in raw, "private request data leaked")
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.5):
                    raise AssertionError("one-request listener still open")
            except ConnectionRefusedError:
                pass
            return json.loads(raw)
        finally:
            if conn is not None:
                conn.close()
            if p.poll() is None:
                p.kill()
            p.wait(timeout=7)
            for stream in (p.stdin, p.stdout, p.stderr):
                stream.close()


def projection(doc, profile):
    equal(doc["schema"], "noko.service.effects/1", "version")
    equal(doc["platform"], "darwin", "platform")
    equal(doc["profile"], profile, "profile")
    equal(doc["scopes"], ["discover", "read"] if profile == "reader" else ["discover"], "scopes")
    rows = doc["rows"]
    expected = sorted(row for row in MATRIX if profile == "reader" or row not in PRIVATE)
    equal([row["id"] for row in rows], expected, "exact bytewise row order")
    by_id = {r["id"]: r for r in rows}
    for key, row in by_id.items():
        equal((row["version"], row["serviceInvocation"]), (1, False), key)
        equal(row["visibilityScopes"], ["discover", "read"] if key in PRIVATE else ["discover"], key)
        actual = [(op["id"], op["effect"], tuple(op["requiredGrants"]), op["reason"]) for op in row["operations"]]
        equal(actual, MATRIX[key], key)
        for op in row["operations"]:
            require(op["cli"].startswith("noko ") and op["input"] and op["output"] and op["requirements"], key)
            equal((op["platforms"], op["routeSupported"]), (["darwin"], True), key)
    equal(by_id["marketing"]["reason"], "deferred", "deferred family")
    for key in ("web.feed", "web.fetch"):
        limits = by_id[key]["operations"][0]["limits"]
        equal(tuple(limits[name] for name in ("urlBytes", "responseBytes", "charsMax", "redirectsMax", "timeoutSeconds")),
              (4096, 8_000_000, 200_000, 10, 120), key)
    for key in ("web.rest_get", "web.rest_write", "web.rest_delete"):
        for op in by_id[key]["operations"]:
            limits = op["limits"]
            equal((limits["responseBytes"], limits["redirectsMax"], limits["timeoutSeconds"], limits["bodyBytes"]),
                  (8_000_000, 0, 120, 65_536 if key == "web.rest_write" else 0), key)
    collect, read, stop = by_id["web.collect"]["operations"]
    equal((collect["limits"]["urlBytes"], collect["limits"]["keyBytes"]), (160, 32), "collect source/key")
    require("checkpoint" in read["persistence"] and "records stop" in stop["persistence"], "checkpoint effects")
    for op in by_id["web.strategy_model"]["operations"]:
        equal((op["limits"]["modelInputBytes"], op["limits"]["modelAnswerBytes"]), (60_000, 65_536), "model bounds")
        require("--model-input --allow-model-input" in op["cli"], "model requires both flags")
    if profile == "reader":
        for key in PRIVATE:
            activation = by_id[key]["operations"][1]
            limits = activation["limits"]
            equal((limits["filesMax"], limits["inputRelease1Bytes"], limits["inputRelease2Bytes"]),
                  (1, 500_000, 1_000_000), key)
            for term in ("store ID", "release pin", "generation", "file digest", "byte caps", "expiry"):
                require(term in activation["requirements"], f"{key} {term}")
        for key, result in (("noko.document.detect", "Classification"), ("noko.document.convert", "Markdown")):
            direct = by_id[key]["operations"][0]
            equal((direct["output"], direct["limits"]["filesMax"], direct["limits"]["catalogFilesMax"],
                   direct["limits"]["inputDefaultBytes"], direct["limits"]["inputBytes"]),
                  (result, 10, 50, 25_000_000, 256_000_000), key)
    return by_id


def no_data(reply, label):
    require(reply.get("data") is None and reply.get("errors"), f"{label} returned data or no error")


def serve_comparison(lab, reader):
    query = {"query": f"{{connectorEffects{{{FIELDS}}}}}"}
    reply = lab.graph(query, status=200)
    data = reply["data"]["connectorEffects"]
    for row in data["rows"]:
        for op in row["operations"]:
            op["limits"] = {k: v for k, v in op["limits"].items() if v is not None}
    wanted = json.loads(json.dumps(reader))
    for row in wanted["rows"]:
        for op in row["operations"]:
            op["limits"] = {k: v for k, v in op["limits"].items() if k in LIMITS.split()}
    equal(data, wanted, "CLI and GraphQL projections")
    explicit = {"query": "query C($id:String,$s:[ServiceScope!]){connectorEffects(id:$id,scopes:$s){scopes rows{id}}}",
                "variables": {"id": "web.feed", "s": ["discover"]}}
    equal(lab.graph(explicit, "inspect")["data"]["connectorEffects"],
          {"scopes": ["discover"], "rows": [{"id": "web.feed"}]}, "variable match")
    equal(lab.graph({"query": "{connectorEffects(scopes:[read]){rows{id}}}"})["data"]["connectorEffects"]["rows"],
          [], "narrowing without discover")
    for query_text, profile in (
        ('{connectorEffects(id:"noko.document.detect"){rows{id}}}', "inspect"),
        ('{connectorEffects(id:"private.fixture"){rows{id}}}', "reader"),
        ("{connectorEffects(scopes:[read]){profile}}", "inspect"),
        ("{connectorEffects(scopes:[discover,discover]){profile}}", "reader"),
        ("{connectorEffects(scopes:[]){profile}}", "reader"),
        ("{connectorEffects(scopes:[web_mutate]){profile}}", "reader"),
        ("{connectorEffects(executableOnly:true){profile}}", "reader"),
        ("{connectorEffects(profile:\"reader\"){profile}}", "reader"),
        ("{connectorEffects{profile} serviceManifest{profile}}", "reader"),
        ("{serviceManifest{profile}}", "reader"),
        ("{x:connectorEffects{profile}}", "reader"),
        ("{connectorEffects{...P}} fragment P on ConnectorEffects {profile}", "reader"),
        ("{connectorEffects @skip(if:true){profile}}", "reader"),
        ("mutation {connectorEffects{profile}}", "reader"),
        ("{connectorEffects{rows{operations{limits{x{y{z{q{w}}}}}}}}}", "reader"),
        ("{connectorEffects{" + " ".join(f"x{i}" for i in range(64)) + "}}", "reader"),
        ("{connectorEffects{profile}}" + " " * 8192, "reader"),
    ):
        no_data(lab.graph({"query": query_text}, profile), query_text[:96])
    no_data(lab.graph(query, header={"Authorization": "Bearer " + "0" * 64}, status=401), "bad bearer")
    no_data(lab.graph(query, header={"Host": "example.invalid"}, status=401), "bad Host")
    no_data(lab.graph(query, header={"Origin": "http://example.invalid"}, status=401), "bad Origin")
    no_data(lab.graph(query, header={"Content-Type": "text/plain"}, status=415), "bad media type")
    no_data(lab.graph(query, method="GET", status=405), "read uses POST")
    no_data(lab.graph(b" " * (16 * 1024 + 1), status=413), "oversized body")

    exact_body = b'{"query":"{connectorEffects{profile}}"}'
    exact_body += b" " * (16 * 1024 - len(exact_body))
    equal(lab.graph(exact_body, status=200)["data"]["connectorEffects"], {"profile": "reader"}, "exact body limit")
    old = lab.graph({"query": "{serviceManifest{rows{id}}}"}, old=True)
    require(any(row["id"] == "shared/command/list" for row in old["data"]["serviceManifest"]["rows"]), "old root lost external row")
    no_data(lab.graph({"query": "{connectorEffects{profile}}"}, old=True), "effects hidden in manifest mode")
    new = lab.graph({"query": "{connectorEffects{rows{id}}}"}, root=lab.old_root)
    equal([r["id"] for r in new["data"]["connectorEffects"]["rows"]], sorted(MATRIX), "source files excluded from effects")


def local_cli(lab):
    root = lab.cli("--help").decode()
    require("noko service discover" in root or "noko service key --help" in root, "top-level service help")
    usage = (b"usage: noko service discover [--root DIR] --profile inspect|reader "
             b"[--scope discover|read ...] [--id ID] [--executable-only]\n"
             b"usage: noko service serve --once --root DIR --profile inspect|reader\n")
    for flag in ("--help", "-h"):
        lab.cli("service", flag, rc=2, expected_error=usage)
    for args, needle in (
        (("service", "--help", "--effects"), b"noko service effects"),
        (("service", "-h", "--effects"), b"noko service effects"),
        (("service", "effects", "--help"), b"Scopes only narrow visibility"),
        (("service", "serve", "--effects", "--help"), b"--effects"),
        (("help", "service"), b"connectorEffects"),
        (("web", "--help"), b"web strategy"),
        (("document", "--help"), b"document detect"),
        (("connector", "--help"), b"noko connector activate"),
        (("connector", "google-service", "--help"), b"Google Service Connector"),
        (("gmail", "--help"), b"gmail"),
    ):
        require(needle in lab.cli(*args), f"missing help {args}")
    prefix = b"noko connector google-service "
    family_help = lab.cli("connector", "google-service", "--help")
    operations = [line[len(prefix):].split(b" ", 1)[0].decode("ascii")
                  for line in family_help.splitlines() if line.startswith(prefix)]
    equal(operations, GOOGLE_SERVICE_OPERATIONS, "Google Service family help order")
    for name in GOOGLE_SERVICE_OPERATIONS:
        operation_help = lab.cli("connector", "google-service", name, "--help")
        require(prefix + name.encode("ascii") + b" " in operation_help, f"{name} help")
    for args in (
        ("service", "unknown"), ("connector", "unknown-family", "--help"),
        ("connector", "google-service", "no-such-operation", "--help"),
        ("connector", "list", "--unknown"),
        ("service", "serve", "--once", "--profile", "reader", "--effects"),
        ("service", "serve", "--once", "--root", lab.root, "--profile", "reader", "--effects", "--effects"),
        ("service", "effects", "--profile", "reader", "--scope", "public_web"),
        ("service", "effects", "--profile", "reader", "--scope", "discover", "--scope", "discover"),
        ("service", "effects", "--profile", "reader", "--id", "x" * 257),
        ("service", "effects", "--profile", "reader", "--root", lab.root),
        ("service", "effects", "--profile", "reader", "--authorize-read"),
    ):
        lab.cli(*args, rc=2)
    for profile, flags in (
        ("inspect", ("--scope", "read")), ("inspect", ("--id", "noko.document.detect")),
        ("reader", ("--id", "Web.fetch")), ("reader", ("--id", "private.fixture")),
        ("reader", ("--id", "web.fetch", "--scope", "read")),
    ):
        lab.cli("service", "effects", "--profile", profile, *flags, rc=1)
    old = json.loads(lab.cli("service", "discover", "--profile", "reader"))
    equal([r["id"] for r in old["rows"]], ["noko.document.convert", "noko.document.detect"], "old discovery rows")
    local = json.loads(lab.cli("connector", "list"))
    equal({(r["id"], r["release"]) for r in local["operations"]}, {(key, rel) for key in PRIVATE for rel in (1, 2)},
          "versioned connector registrations")
    for row in local["operations"]:
        require(row["pinVerified"], "local registration pin no longer verifies")
    reader = lab.effects()
    projection(reader, "reader")
    projection(lab.effects("inspect"), "inspect")
    equal(lab.effects("reader", "--scope", "read")["rows"], [], "CLI narrowed to read")
    equal(lab.effects("reader", "--scope", "discover")["rows"], lab.effects("inspect")["rows"], "CLI narrowed to discover")
    equal(lab.effects("reader", "--id", "web.fetch")["rows"], [r for r in reader["rows"] if r["id"] == "web.fetch"], "exact CLI ID")
    return reader


def fixture_dispatch(lab, driver, path):
    run = web_fixture.Run(driver, lab.binary, path)
    c = web_fixture.Case(run, "routes")
    source = strategies.SOURCE
    host = web_fixture.PAGE
    feed = web_fixture.typed('<?xml version="1.0"?><rss version="2.0"><channel><title>test</title>'
                             '<item><title>fixture</title><link>https://page.web.test/item</link></item>'
                             '</channel></rss>', "application/rss+xml")
    with c.server(script=[web_fixture.typed("fixture", "text/plain"), feed]) as server:
        for cmd, tail in (("fetch", ()), ("feed", ("--limit", "1"))):
            r = c.web(cmd, source, *tail, servers={host: server})
            equal((r.code, r.data["kind"]), (0, "feed" if cmd == "feed" else "text"), cmd)
        equal([req["method"] for req in server.requests], ["GET", "GET"], "fetch and feed peer methods")

    with c.server(script=[web_fixture.typed(collection.index(("bookmark", "article/a")))]) as server:
        r = c.web("collect", source, "--key", "index", servers={host: server})
        equal((r.code, r.json["count"]), (0, 1), "collect")
        got = c.web("read", source, "--key", "index", servers={host: server})
        equal(got.json, r.json, "read stored collection")
        stopped = c.web("stop", source, "--key", "separate", servers={host: server})
        equal(stopped.json["phase"], "stopped", "record local stop")
        equal([(req["method"], req["path"]) for req in server.requests], [("GET", "/news/")], "read and stop wire count")

    # A real approval fixture must survive inspection. The same reader cannot
    # replace it when it is absent, even with explicit REST method intent.
    with c.server() as server:
        approved = strategies.mutation(c, "POST")
        expected = state(c.dir)
        listed = json.loads(lab.cli("service", "effects", "--profile", "reader", "--id", "web.rest_write", home=c.dir))
        equal(listed["rows"][0]["serviceInvocation"], False, "no promotion from discovery to write")
        equal(state(c.dir), expected, "comparison preserved the independently created approval")
        equal(server.requests, [], "no comparison peer requests")
        approved.unlink()
        denied = strategies.rest(c, server, "--method", "POST", "--approve-mutation", "POST")
        strategies.denial(denied, server)

    # Exact methods/bodies, ungranted and stale refusal, one use and no redirects.
    strategies.web_rest_bound(web_fixture.Case(run, "rest"))
    strategies.web_strategy_reopen(web_fixture.Case(run, "strategy"))
    model_case = web_fixture.Case(run, "model")
    model = strategies.Model(model_case)
    with model_case.server(script=[web_fixture.typed(web_fixture.FIXTURE)]) as server:
        for action, revision in (("learn", 0), ("update", 1), ("apply", 2)):
            tail = ("--revision", str(revision)) if action == "update" else ()
            denied = model.run(server, action, *tail, *strategies.MODEL_FLAGS)
            equal((denied.status, denied.dialed), ("permission_denied", []), "model needs its own approval")
            model.grant(action, revision)
            admitted = model.run(server, action, *tail, *strategies.MODEL_FLAGS)
            equal(admitted.code, 0, f"fixture model {action}")
        equal(len(model.launches()), 3, "one synthetic model turn for each approval")
        equal([req["method"] for req in server.requests], ["GET"] * 3, "model samples")
        for req in server.requests:
            require(not {k.lower() for k, _ in req["headers"]} & {"authorization", "cookie", "proxy-authorization"},
                    "credential on model sample")


def discover_effects(binary, driver, root):
    lab = Local(binary, root / "ship")
    before = state(lab.directory)
    reader = local_cli(lab)
    serve_comparison(lab, reader)
    equal(state(lab.directory), before, "no writes, child sentinel, or approval consumption during comparison")
    for verb, result in (("detect", "classification"), ("convert", "markdown")):
        args = ("document", verb, "--directory", lab.root, "--file", lab.document.name)
        lab.cli(*args, rc=2, document=True)
        batch = json.loads(lab.cli(*args, "--authorize-read", document=True))
        equal((batch["result"], batch["succeeded"], batch["items"][0]["format"]), (result, 1, "csv"),
              f"real local document {verb}")
    fixture_dispatch(lab, driver, root / "fixture")
    print("discover_effects: CLI, GraphQL and offline operation matrix checked", flush=True)
    return reader


def main():
    require(sys.platform == "darwin", "Darwin Seatbelt and IPv4 loopback are required")
    require(len(sys.argv) in (3, 4), __doc__)
    binary, driver, *release = [Path(p).resolve(strict=True) for p in sys.argv[1:]]
    with tempfile.TemporaryDirectory(prefix="noko-effects-") as temp:
        root = Path(temp).resolve()
        probe = subprocess.run(["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)",
                                "/usr/bin/true"], cwd=root, env={"HOME": str(root)}, capture_output=True, timeout=5)
        require(probe.returncode == 0, "Seatbelt unavailable")
        golden = discover_effects(binary, driver, private_dir(root / "check"))
        if release:
            equal(discover_effects(release[0], driver, private_dir(root / "release")), golden, "check and release projections")


if __name__ == "__main__":
    main()
