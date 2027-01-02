#!/usr/bin/env python3
"""Exercise the real catalog and runtime with a DNS/TLS-only staged CLI."""
from contextlib import ExitStack
import gzip
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(ROOT / p) for p in ("scripts", "odin/catalog", "tests/connector_base",
                                         "tests/provider_transport/loopback_tls")]
import check_modes
from fixture_fds import fixture_fds, fd_env
from pki import Pki
from server import Server, reply

PAGE, OTHER = "page.workflow.test", "redirect.workflow.test"
BING, DUCK = "www.bing.com", "html.duckduckgo.com"
GITHUB, HN, EXA = "api.github.com", "hn.algolia.com", "openrouter.ai"
TOKEN = "synthetic-public-workflow-key-4537"
TIMEOUT = 45


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def patch(path, old, new):
    source = path.read_text()
    require(source.count(old) == 1, f"fixture replacement anchor changed in {path.name}")
    path.write_text(source.replace(old, new))


def command(argv, cwd, env, log, pass_fds=()):
    with subprocess.Popen(argv, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          pass_fds=pass_fds, process_group=0) as child:
        try:
            stdout, stderr = child.communicate(timeout=TIMEOUT)
        except subprocess.TimeoutExpired:
            os.killpg(child.pid, signal.SIGKILL)
            stdout, stderr = child.communicate()
            log.write_bytes(f"timeout exit={child.returncode}\n".encode() + stdout + stderr)
            raise
    require(TOKEN.encode() not in stdout and TOKEN.encode() not in stderr, "credential appeared in terminal output")
    log.write_bytes(f"exit={child.returncode}\n".encode() + stdout + stderr)
    return child.returncode, stdout, stderr


def stage(root):
    root.mkdir(mode=0o700)
    shutil.copytree(ROOT / "odin", root / "odin")
    (root / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
    adapters = root / "odin/connectors/publicworkflow"
    for name, authority in (("page", "any_host = true"), ("search", "hosts = family.hosts")):
        adapter = adapters / f"{name}.odin"
        patch(adapter, "dst: []u8, a: mem.Allocator) -> (int, Result)",
              "dst: []u8, a: mem.Allocator, fixture: ^transport.Test_Setup) -> (int, Result)")
        patch(adapter, "transport.client_open(&client, {" + authority + "}, a)",
              "transport.client_open(&client, {" + authority + ", test = fixture}, a)")
    source = root / "odin/cmd/noko/public_workflow_darwin.odin"
    shutil.copy(HERE / "fixture_darwin.odin", source.with_name("public_workflow_fixture_darwin.odin"))
    patch(source, "if cfg == nil {return {}, false}", "if cfg == nil || fixture_revoked() {return {}, false}")
    patch(source, "n: int\n\tcode: public.Result", """fixture: Fixture_Transport
	defer mem.dynamic_arena_destroy(&fixture.arena)
	defer cert_store.destroy(&fixture.roots)
	if !fixture_open(&fixture, a) {return 0, .Failed}
	n: int
	code: public.Result""")
    patch(source, 'import "core:crypto/sha2"', 'import "core:crypto/sha2"\nimport "core:crypto/cert_store"')
    patch(source, "{cfg, public_workflow_secret, cfg.model, cfg.approved}, out, a)",
          "{cfg, fixture_secret, cfg.model, cfg.approved}, out, a, &fixture.setup)")
    patch(source, "public.page(view, rights, out, a)", "public.page(view, rights, out, a, &fixture.setup)")
    return root


def private_env(root):
    for name in ("home", "tmp"):
        (root / name).mkdir(mode=0o700)
    return {"PATH": os.environ["PATH"], "HOME": str(root / "home"),
            **dict.fromkeys(("TMPDIR", "TMP", "TEMP"), str(root / "tmp"))}


def compile_fixture(staged, name):
    scratch = staged / f"build-{name}"
    scratch.mkdir(mode=0o700)
    env = private_env(scratch)
    out = staged / name
    argv = ["odin", "build", "odin/cmd/noko", check_modes.tool(), "-define:RUNHOST_DRIVER=true",
            "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access",
            "-vet-packages:publicworkflow,flowplan,connector_web,flowrun,runhost", "-out:" + str(out)]
    code, _, errors = command(argv, staged, env, scratch / "build.log")
    require(code == 0, f"fixture compiler exit {code}, {scratch / 'build.log'}\n{errors.decode(errors='replace')}")
    return out


def plan(name, *operations):
    nodes = [{"id": "s", "kind": "literal", "text": "ready"}]
    for i, options in enumerate(operations):
        nodes.append({"id": f"op{i}", "kind": "native", "native": options})
    return (json.dumps({"format": "noko-plan-2", "id": name, "entryStepId": "s", "nodes": nodes,
                        "steps": [{"id": n["id"], "nodeId": n["id"]} for n in nodes],
                        "transitions": [{"fromStepId": a["id"], "target": {"kind": "local", "toStepId": b["id"]}}
                                        for a, b in zip(nodes, nodes[1:])]}, separators=(",", ":")) + "\n").encode()


def page(host=PAGE, path="/read", **options):
    return {"op": "public.page", "url": f"https://{host}{path}", **options}


def search(*providers, **options):
    return {"op": "public.search", "query": "parseInput & sources", "providers": list(providers), **options}


def html(text):
    return reply(body=f"<html><title>Fixture</title><p>{text}</p></html>".encode(),
                 headers=[("Content-Type", "text/html")])


def result_files(store, run):
    return sorted(p for p in (store / f"h-{run:016x}").glob("r-*"))


class Case:
    def __init__(self, root, stock, staged, stack):
        root.mkdir(mode=0o700)
        self.root, self.stock, self.staged = root, stock, staged
        self.env = private_env(root)
        self.env.update(NOKO_PUBLIC_SEARCH_MODEL=f"fixture/{os.getpid():x}",
                        NOKO_PUBLIC_SEARCH_ACCOUNT="fixture-account",
                        NOKO_PUBLIC_SEARCH_POLICY_GENERATION="1",
                        NOKO_PUBLIC_SEARCH_CREDENTIAL="OPENROUTER_API_KEY", OPENROUTER_API_KEY=TOKEN,
                        PW_TRANSPORT=str(root / "transport.json"))
        for name in ("config", "store", "project", "runs", "logs"):
            (root / name).mkdir(mode=0o700)
        self.runs = root / "runs"
        self.fds = stack.enter_context(fixture_fds(root))
        fd_env(self.env, self.fds)
        self.count = 0
        self.servers, self.endpoints = {}, []
        self.call("catalog", "init", binary=self.stock, expected=0)

    def fixture(self, stack, host, actions, bad_tls=False, arrived=None):
        folder = self.root / host
        folder.mkdir(mode=0o700)
        pki = Pki.generate(folder, domain=host)
        cert, key = pki.leaves["wrong_san" if bad_tls else "good"]
        server = stack.enter_context(Server(cert, key, actions, arrived=arrived))
        self.servers[host] = server
        self.endpoints.append(dict(host=host, port=server.port, ca=str(pki.ca_pem)))
        self.transport()
        return server

    def transport(self, mixed=""):
        (self.root / "transport.json").write_text(json.dumps({"endpoints": self.endpoints, "mixed": mixed}))

    def child_env(self, settings=None):
        scratch = tempfile.mkdtemp(prefix="child.", dir=self.root / "tmp")
        return {**self.env, **dict.fromkeys(("TMPDIR", "TMP", "TEMP"), scratch), **(settings or {})}

    def call(self, *args, binary=None, expected=None, **settings):
        self.count += 1
        log = self.root / "logs" / f"{self.count:03}.log"
        code, out, err = command([binary or self.staged, "workflow", *map(str, args)], self.root,
                                 self.child_env(settings), log, self.fds)
        if expected is not None:
            require(code == expected, f"{args[:2]} exit={code}, wanted {expected} ({log}): {out[:300]!r} {err[:300]!r}")
        return code, out, err

    def register(self, name, source, overwrite=False):
        rel = name + ".json"
        path = self.root / "project" / rel
        path.write_bytes(source)
        path.chmod(0o600)
        options = ["--overwrite"] if overwrite else []
        self.call("register", rel, *options, binary=self.stock, expected=0)
        _, raw, _ = self.call("catalog", "show", name, binary=self.stock, expected=0)
        detail = json.loads(raw)
        require(detail["revision"] == hashlib.sha256(source).hexdigest(), "catalog definition digest differs")
        _, exported, _ = self.call("catalog", "export", name, binary=self.stock, expected=0)
        require(exported == source, "catalog changed authored bytes")
        return detail["snapshot"]

    def op(self, verb, rid, *args, **settings):
        return self.call(verb, "--store", self.runs, "--run-id", rid, *args, **settings)

    def run(self, rid, token, *grants, **settings):
        return self.op("run", rid, "--catalog-snapshot", token, *grants, **settings)

    def writes(self, rid):
        return {p.name: p.read_bytes() for p in result_files(self.runs, rid)}

    def results(self, rid):
        return [json.loads(raw) for raw in self.writes(rid).values() if raw.startswith(b"{")]

    def count_wire(self):
        return sum(len(s.requests) for s in self.servers.values())

    def model(self, name, **observed):
        trace = self.root.parent / "model" / f"{name}_run.itf.json"
        data = json.loads(trace.read_bytes())
        require(data["#meta"]["status"] == "ok" and data["vars"] == ["s"], f"invalid public-workflow trace {name}")
        state = data["states"][-1]["s"]
        for field, actual in observed.items():
            expected = state[field]
            if isinstance(expected, dict):
                expected = int(expected["#bigint"])
            require(actual == expected, f"{name}: {field} differs from the directed model trace")


def page_and_reopen(c, stack):
    listener = c.fixture(stack, PAGE, lambda r: html(r["path"]))
    src = plan("frozen", page(path="/first"), page(path="/original"))
    token = c.register("frozen", src)
    validated = c.call("validate", "--file", c.root / "project/frozen.json", binary=c.stock, expected=0)[1]
    require([x["op"] for x in json.loads(validated)["stepKinds"]] == ["public.page", "public.page"],
            "validate did not report native operations")
    granted = ["--authorize-launch", "--public-page", PAGE.upper() + "."]
    c.run(1, token, *granted, expected=42, RH_CRASH_POINT="after_receipt_commit:2")
    require([r["path"] for r in listener.requests] == ["/first"], "cut did not follow the first native receipt")
    prior = c.writes(1)
    require(len(prior) == 1, "the first native receipt did not stage exactly one result")
    saved = c.runs / "h-0000000000000001"
    binding = saved / "binding"
    require(binding.read_bytes()[:8] == b"NOKONAT1", "native binding uses another magic")
    _, before_raw, _ = c.op("status", 1, expected=0)
    replaced = c.register("frozen", plan("frozen", page(path="/substituted")), overwrite=True)
    require(replaced != token, "head replacement left the original selection current")
    require(c.run(2, token, *granted)[0] != 0, "stale start accepted")
    require(c.op("resume", 1)[0] != 0, "resume with no native grant accepted")
    require(c.op("resume", 1, "--authorize-launch", "--public-page", PAGE + "," + OTHER)[0] != 0,
            "changed native grant accepted")
    require(c.writes(1) == prior, "denied resume wrote results")
    for name in ("source", "instance", "snapshot"):
        private = saved / name
        original = private.read_bytes()
        altered = bytes([original[0] ^ 1]) + original[1:]
        private.write_bytes(altered)
        try:
            require(c.op("resume", 1, *granted)[0] != 0, f"crossed {name} admitted")
        finally:
            private.write_bytes(original)
    require(len(listener.requests) == 1 and c.writes(1) == prior, "crossed binding dispatched or wrote a result")
    _, after_raw, _ = c.op("resume", 1, *granted, expected=0)
    require([r["path"] for r in listener.requests] == ["/first", "/original"], "unfrozen URL or duplicate request")
    before, after = json.loads(before_raw), json.loads(after_raw)
    first = [receipt for receipt in before["receipts"] if int(receipt["key"][1]) == 1 and receipt["output"]]
    require(len(first) == 1, "first native receipt is missing")
    data = next(iter(prior.values()))
    require(first[0]["output"] == {"size": str(len(data)), "hash": hashlib.sha256(data).hexdigest()},
            "native receipt did not commit the exact bytes")
    require(before["snapshot"] == after["snapshot"] == token, "reopen changed frozen snapshot")
    require(after["receipts"][:len(before["receipts"])] == before["receipts"], "reopen changed committed receipt")
    require(all(c.writes(1).get(name) == content for name, content in prior.items()), "reopen rewrote a result")
    require(len(c.results(1)) == 2 and all(row["untrusted"] for row in c.results(1)), "missing bounded result")
    c.model("page", lookups=0, sends=sum(r["path"] == "/first" for r in listener.requests),
            receipts=sum(int(r["key"][1]) == 1 and r["output"] is not None for r in after["receipts"]))
    original = binding.read_bytes()
    forged = b"NOKOCAT1" + original[8:200]
    binding.write_bytes(forged + hashlib.sha256(forged).digest())
    require(c.op("status", 1)[0] != 0, "crossed ordinary magic accepted after checksum recomputation")
    binding.write_bytes(original)


def uncertain(c, stack):
    server = c.fixture(stack, PAGE, [html("staged only")])
    token = c.register("uncertain", plan("uncertain", page()))
    grant = ["--authorize-launch", "--public-page", PAGE]
    c.run(3, token, *grant, expected=42, RH_CRASH_POINT="after_result_sync")
    require(len(server.requests) == 1 and len(c.writes(3)) == 1, "uncertain cut did not follow the response")
    c.op("resume", 3)
    _, after, _ = c.op("status", 3, expected=0)
    view = json.loads(after)
    require(view["terminal"]["cause"] == "ambiguous" and len(view["terminal"]["uncertain"]) == 1,
            "uncertain native attempt did not stop for inspection")
    require(len(server.requests) == 1, "reopen repeated an uncertain request")
    c.model("uncertain", sends=len(server.requests), uncertain=len(view["terminal"]["uncertain"]) == 1,
            receipts=sum(int(r["key"][1]) == 1 and r["output"] is not None for r in view["receipts"]))


def refusals_and_hops(c, stack):
    other = c.fixture(stack, OTHER, [html("redirect target")])
    origin = c.servers[PAGE]
    origin.script = lambda request: reply(302, headers=[("Location", {
        "/relative": "/next", "/absolute": f"https://{OTHER}/next",
        "/private": "https://private.workflow.test/read",
        "/mixed": "https://mixed.workflow.test/read",
        "/loop": "/loop", "/downgrade": f"http://{PAGE}/next",
    }[request["path"]])]) if request["path"] != "/next" else html("relative target")
    token = c.register("redirects", plan("redirects", page(path="/relative")))
    shadow = load("plugin_fixture", ROOT / "tests/plugin_steps/check.py")
    markers = shadow.public_workflow_shadow(c.root / "home", c.root)
    before = c.count_wire()
    for i, grant in enumerate((
        [], ["--authorize-launch", "--public-search", "bing-rss"],
        ["--authorize-launch", "--public-page", "*.workflow.test"],
        ["--authorize-launch", "--public-page", PAGE, "--plugins", c.root],
        ["--authorize-launch", "--public-page", PAGE, "--commands", c.root],
        ["--authorize-launch", "--public-page", PAGE, "--sandbox", "full-access"],
        ["--authorize-launch", "--authorize-launch", "--public-page", PAGE],
    ), 10):
        code, _, err = c.run(i, token, *grant)
        require(code != 0 and b"dns " not in err and b"credential-lookup" not in err, "pre-dispatch refusal did work")
    require(c.count_wire() == before and not any(m.exists() for m in markers), "pre-dispatch effect or plugin fallback")
    c.run(20, token, "--authorize-launch", "--public-page", PAGE, expected=0)
    require([r["path"] for r in origin.requests[-2:]] == ["/relative", "/next"], "relative hop did not retain its authority")
    token = c.register("absolute", plan("absolute", page(path="/absolute")))
    c.run(21, token, "--authorize-launch", "--public-page", PAGE)
    require(not other.requests and all("text" not in p for p in c.results(21)),
            "ungranted redirect delivered a page")
    c.run(22, token, "--authorize-launch", "--public-page", f"{PAGE},{OTHER}", expected=0)
    require(len(other.requests) == 1, "granted redirect reached the wrong target")
    c.transport(mixed="mixed.workflow.test")
    for i, case in enumerate(("private", "mixed", "loop", "downgrade"), 23):
        name = f"deny-{case}"
        target = c.register(name, plan(name, page(path="/" + case)))
        before = len(origin.requests)
        _, _, err = c.run(i, target, "--authorize-launch", "--public-page",
                          f"{PAGE},private.workflow.test,mixed.workflow.test")
        require(all("text" not in p for p in c.results(i)), "denied redirect published a page")
        expected_count = 6 if case == "loop" else 1
        require(len(origin.requests) - before == expected_count, f"{case} escaped its hop budget")
        if case in ("private", "mixed"):
            require(f"dns {case}.workflow.test".encode() in err, "DNS check did not run on the redirected hop")
    target = c.register("blocks", plan("blocks", page(blockedHosts=["WORKFLOW.TEST."])))
    before = c.count_wire()
    require(c.run(29, target, "--authorize-launch", "--public-page", PAGE)[0] != 0 and c.count_wire() == before,
            "blocked initial URL reached the transport")
    require(not any(m.exists() for m in markers), "plugin fallback on native failure")


def network_limits(c, stack):
    bad = "bad-tls.workflow.test"
    socket = c.fixture(stack, bad, [html("must not be received")], bad_tls=True)
    token = c.register("bad-tls", plan("bad-tls", page(bad)))
    c.run(35, token, "--authorize-launch", "--public-page", bad)
    require(socket.connections != 0 and not socket.requests and all("text" not in r for r in c.results(35)),
            "bad TLS reached the request stage")
    server = c.servers[PAGE]
    modes = (
        ("wire-exact", reply(body=b"x" * 2_000_000, headers=[("Content-Type", "text/plain")]), True),
        ("wire-over", reply(body=b"x" * 2_000_001, headers=[("Content-Type", "text/plain")]), False),
        ("gzip-exact", reply(body=gzip.compress(b"x" * 2_000_000),
                             headers=[("Content-Type", "text/plain"), ("Content-Encoding", "gzip")]), True),
        ("gzip-over", reply(body=gzip.compress(b"x" * 2_000_001),
                            headers=[("Content-Type", "text/plain"), ("Content-Encoding", "gzip")]), False),
        ("output-over", reply(body=("😀" * 18000).encode(), headers=[("Content-Type", "text/plain; charset=utf-8")]), False),
        ("feed", reply(body=b"<rss><channel /></rss>", headers=[("Content-Type", "application/rss+xml")]), False),
    )
    for rid, (name, response, accepted) in enumerate(modes, 60):
        server.script = [response]
        token = c.register(name, plan(name, page()))
        c.run(rid, token, "--authorize-launch", "--public-page", PAGE)
        results = [r for r in c.results(rid) if "text" in r]
        require(bool(results) == accepted, f"{name} wrong acceptance")
        if accepted:
            require(len(results[0]["text"]) == 20000 and results[0]["truncated"], f"{name} text budget")


def providers(c, stack):
    github_body = b'{"items":[{"private":false,"full_name":"org/repo","html_url":"https://example.org/source?utm_a=2#f"},{"private":true,"full_name":"hidden/private","html_url":"https://example.org/private"}]}'
    github = c.fixture(stack, GITHUB, [reply(body=github_body)])
    hn = c.fixture(stack, HN, [reply(429), reply(body=b'{"hits":[{"objectID":"42","title":"Story"}]}')])
    rss = b'<rss><channel><item><title>Source</title><link>https://example.org/source</link></item><item><title>Blocked</title><link>https://sub.x.com/</link></item></channel></rss>'
    bing = c.fixture(stack, BING, [reply(body=rss)])
    duck = c.fixture(stack, DUCK, [reply(body=b'<a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.org%2Fsource">same</a><a class="result__a" href="https://example.org/new">next</a>')])
    citations = b'{"choices":[{"message":{"annotations":[{"type":"url_citation","url_citation":{"url":"https://example.org/exa"}}]}}]}'
    exa = c.fixture(stack, EXA, [reply(body=citations)])
    operations = (
        search("github-repositories", "hn-algolia", max_query_variants=2, identifier_fallback=True),
        search("bing-rss", "duckduckgo-html"), search("openrouter-exa"),
    )
    token = c.register("discovery", plan("discovery", *operations))
    selectors = ["--authorize-launch", "--public-search",
                 "hn-algolia,openrouter-exa,bing-rss,github-repositories,duckduckgo-html"]
    before = c.count_wire()
    require(c.run(30, token, "--authorize-launch", "--public-page", PAGE)[0] != 0 and c.count_wire() == before,
            "page-only grant admitted discovery")
    _, _, diagnostics = c.run(31, token, *selectors, expected=0)
    require(b"dns " not in diagnostics, "search resolved an ungranted candidate")
    require([r["path"] for r in github.requests] == ["/search/repositories?q=parseInput+%26+sources&per_page=10",
                                                     "/search/repositories?q=parseInput&per_page=10"], "GitHub order/query")
    require([r["path"] for r in hn.requests] == ["/api/v1/search?query=parseInput+%26+sources&tags=story&hitsPerPage=10"],
            "HN 429 did not stop variants")
    require([r["path"] for r in bing.requests] == ["/search?q=parseInput+%26+sources&format=rss&cc=US&setlang=en-US"], "Bing route")
    require([r["path"] for r in duck.requests] == ["/html/?q=parseInput+%26+sources&kl=us-en"], "Duck route")
    require(len(exa.requests) == 1 and exa.requests[0]["method"] == "POST" and exa.requests[0]["path"] == "/api/v1/chat/completions",
            "authenticated endpoint/method")
    require(json.loads(exa.requests[0]["body"])["model"] == c.env["NOKO_PUBLIC_SEARCH_MODEL"], "model did not come from configuration")
    order = sorted((r["time"], host) for host in (GITHUB, HN, BING, DUCK, EXA)
                   for r in c.servers[host].requests)
    require([host for _, host in order] == [GITHUB, GITHUB, HN, BING, DUCK, EXA], "provider order on the wire")
    for host, server in c.servers.items():
        for r in server.requests:
            authorization = [v for k, v in r["headers"] if k.lower() == "authorization"]
            require(authorization == (["Bearer " + TOKEN] if host == EXA else []), "credential escaped the selected provider")
            require(r["method"] == ("POST" if host == EXA else "GET"), "unexpected method in public workflow transcript")
    rows = c.results(31)
    require(len(rows) == 3 and all(row["untrusted"] for row in rows), "search output lacks receipts or trust marker")
    partial = next(row for row in rows if row["request_budget"] == 4)
    require([p["status"] for p in partial["providers"]] == ["ok", "ok", "provider-unavailable"],
            "partial search did not retain attempt status order")
    require([r["url"] for r in partial["results"]] == ["https://example.org/source"], "deduplication/private filtering")
    combined = c.register("combined", plan("combined", search("openrouter-exa"), page()))
    c.run(32, combined, *selectors[:2], "openrouter-exa", "--public-page", PAGE, expected=0)
    require(c.servers[PAGE].requests[-1]["path"] == "/read", "combined grant did not fetch authored page")
    require(not any(k.lower() == "authorization" for k, _ in c.servers[PAGE].requests[-1]["headers"]),
            "combined grant leaked search credential to page")
    scoped = ["--authorize-launch", "--public-search", "openrouter-exa", "--public-page", PAGE]
    before_exa, before_page = len(exa.requests), len(c.servers[PAGE].requests)
    c.run(36, combined, *scoped, expected=42, RH_CRASH_POINT="after_receipt_commit:2")
    require(c.op("resume", 36, *scoped, NOKO_PUBLIC_SEARCH_POLICY_GENERATION="2")[0] != 0,
            "changed provider configuration seal admitted")
    require(len(exa.requests) == before_exa + 1 and len(c.servers[PAGE].requests) == before_page,
            "configuration drift reached the transport")
    c.op("resume", 36, *scoped, expected=0)
    require(len(exa.requests) == before_exa + 1 and len(c.servers[PAGE].requests) == before_page + 1,
            "matching policy did not resume the frozen combined workflow")
    before = c.count_wire()
    truncated = c.register("truncated", plan("truncated", search("bing-rss", "duckduckgo-html", max_providers=1)))
    require(c.run(37, truncated, "--authorize-launch", "--public-search", "bing-rss")[0] != 0 and c.count_wire() == before,
            "provider selection was checked only after truncation")
    auth_only = c.register("auth-only", plan("auth-only", search("openrouter-exa")))
    auth = ["--authorize-launch", "--public-search", "openrouter-exa"]
    sent = len(exa.requests)
    c.run(33, auth_only, *auth, expected=0, OPENROUTER_API_KEY="")
    require(len(exa.requests) == sent and c.results(33)[0]["providers"][0]["status"] == "credentials-unavailable",
            "missing token did not remain unavailable")
    exa.script = [reply(body=json.dumps({"choices": [{"message": {"annotations": [
        {"type": "url_citation", "url_citation": {"url": "https://example.org/" + TOKEN}}]}}]}).encode())]
    c.run(34, auth_only, *auth)
    require(all("results" not in row for row in c.results(34)), "reflected credential produced a result")
    anonymous_before = len(c.servers[PAGE].requests)
    exa.script = [reply(302, headers=[("Location", f"https://{PAGE}/read")])]
    c.run(38, auth_only, *auth, expected=0)
    status = c.results(38)[0]["providers"][0]
    require(status["http_status"] == 302 and status["status"] == "provider-unavailable" and
            len(c.servers[PAGE].requests) == anonymous_before, "provider followed a redirect")
    exa.script = [reply(body=b'{"choices":[{"message":{}}]}')]
    c.run(39, auth_only, *auth, expected=0)
    empty = c.results(39)[0]
    require(empty["results"] == [] and empty["providers"][0]["status"] == "no-recognized-results",
            "valid empty response was misclassified")


def revoke(c, stack):
    exa = c.fixture(stack, EXA, [reply(body=b'{"choices":[{"message":{}}]}')])
    token = c.register("revoked", plan("revoked", search("openrouter-exa")))
    marker = c.root / "revoke"
    code, _, err = c.run(40, token, "--authorize-launch", "--public-search", "openrouter-exa", PW_REVOKE=str(marker))
    require(marker.is_file() and err.count(b"credential-lookup") == 1, "revocation did not reach the credential/send barrier")
    require(not exa.requests, "revoked dispatch sent a request")
    require(code != 0 or all("results" not in row for row in c.results(40)), "revoked dispatch published a search result")
    c.model("revoked", lookups=err.count(b"credential-lookup"), sends=len(exa.requests),
            receipts=sum("results" in row for row in c.results(40)))


def revoke_between_effects(c, stack):
    marker = c.root / "between-providers"
    def first_provider(_):
        marker.touch()
        return reply(body=b'{"items":[]}')
    first = c.fixture(stack, GITHUB, first_provider)
    second = c.fixture(stack, HN, [reply(body=b'{"hits":[]}')])
    token = c.register("between-providers", plan("between-providers", search("github-repositories", "hn-algolia")))
    c.run(44, token, "--authorize-launch", "--public-search", "github-repositories,hn-algolia", PW_REVOKE=str(marker))
    require(len(first.requests) == 1 and not second.requests and all("results" not in row for row in c.results(44)),
            "revocation between providers left a later send or result")

    before_hop = c.root / "before-hop"
    def redirect(_):
        before_hop.touch()
        return reply(302, headers=[("Location", f"https://{OTHER}/next")])
    origin = c.fixture(stack, PAGE, redirect)
    next_host = c.fixture(stack, OTHER, [html("must not be reached")])
    token = c.register("before-hop", plan("before-hop", page()))
    c.run(45, token, "--authorize-launch", "--public-page", f"{PAGE},{OTHER}", PW_REVOKE=str(before_hop))
    require(len(origin.requests) == 1 and not next_host.requests and all("text" not in row for row in c.results(45)),
            "revocation between hops left a later send or result")


def stop_stalled(c, stack):
    arrived = c.root / "stalled"
    server = c.fixture(stack, PAGE, [reply(body=b"x" * 4096, headers=[("Content-Type", "text/plain")], trickle=0.2)], arrived=arrived)
    token = c.register("stall", plan("stall", page(path="/stall"), page(path="/later")))
    argv = [c.staged, "workflow", "run", "--store", c.runs, "--run-id", "50", "--catalog-snapshot", token,
            "--authorize-launch", "--public-page", PAGE]
    with subprocess.Popen(argv, cwd=c.root, env=c.child_env(), pass_fds=c.fds, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, process_group=0) as child:
        try:
            end = time.monotonic() + 10
            while not arrived.exists() and child.poll() is None and time.monotonic() < end:
                threading.Event().wait(0.02)
            require(arrived.exists(), "fixture did not observe the stalled request")
            began = time.monotonic()
            c.op("cancel", 50, expected=0)
            out, err = child.communicate(timeout=5)
            require(time.monotonic() - began < 5, "cancel did not join bounded transport")
        finally:
            if child.poll() is None:
                os.killpg(child.pid, signal.SIGKILL)
            final_out, final_err = child.communicate()
            (c.root / "logs/stalled.log").write_bytes(f"exit={child.returncode}\n".encode() + final_out + final_err)
    require(len(server.requests) == 1 and not c.writes(50), "stopped worker sent a later request or persisted a result")
    c.model("stopped", sends=len(server.requests), receipts=len(c.writes(50)))


def main():
    if len(sys.argv) == 5 and sys.argv[1] == "revoke":
        with ExitStack() as stack:
            revoke(Case(Path(sys.argv[4]), Path(sys.argv[2]), Path(sys.argv[3]), stack), stack)
        return
    stock, work = map(lambda p: Path(p).resolve(), sys.argv[1:])
    staged = stage(work / "staged")
    binary = compile_fixture(staged, "loopback")
    with ExitStack() as stack:
        case = Case(work / "catalog", stock, binary, stack)
        page_and_reopen(case, stack)
        refusals_and_hops(case, stack)
        network_limits(case, stack)
        case.servers[PAGE].script = [html("combined page")]
        providers(case, stack)
    for name, scenario in (("cancel", stop_stalled), ("revoke", revoke), ("between", revoke_between_effects), ("uncertain", uncertain)):
        with ExitStack() as stack:
            scenario(Case(work / name, stock, binary, stack), stack)
    patch(staged / "odin/runhost/native_host_darwin.odin", "id, valid := slot.adapter.identity(slot.adapter.ctx, slot.op, slot.view)\n\t\tallowed = valid && id == slot.identity",
          "id, valid := slot.adapter.identity(slot.adapter.ctx, slot.op, slot.view)\n\t\tallowed = valid && id == slot.identity || slot.op == .Public_Search")
    mutant = compile_fixture(staged, "revocation-mutant")
    mutation = work / "mutant"
    env = dict(os.environ)
    code, _, err = command([sys.executable, "-B", str(HERE / "check.py"), "revoke", str(stock), str(mutant), str(mutation)],
                           ROOT, env, work / "mutation.log")
    require(code == 1 and b"revoked dispatch sent a request" in err, "revocation mutation did not fail at the wire oracle")
    for path in work.glob("**/runs/**/*"):
        if path.is_file():
            require(TOKEN.encode() not in path.read_bytes(), f"synthetic credential persisted in {path.name}")
    print(f"Public workflow CLI, loopback transport and revocation mutation passed. Logs: {work}")


if __name__ == "__main__":
    main()
