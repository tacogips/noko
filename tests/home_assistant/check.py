#!/usr/bin/env python3
"""Exercise stored runs against an offline TLS sink and retain terminal evidence."""
from contextlib import ExitStack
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
import fault_controls
from test_completion import problem
from fixture_fds import fixture_fds, fd_env
from pki import Pki
from server import Server, reply


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


public = load("public_workflow_fixture", ROOT / "tests/public_workflow/check.py")
require, patch, plan = public.require, public.patch, public.plan
HOST = "assistant.fixture.test"
ORIGIN = f"https://{HOST}"
TOKEN = 'synthetic-home-Key"453'
LOOKUP = b"home-credential-lookup"
DNS = b"home-dns"
SELECTOR = "--home-assistant-grant"
TIMEOUT = 45
VET = ["-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access"]


def saved(log, code, stdout, stderr, argv):
    # Keep all evidence while preventing an intentionally bad control from
    # persisting the test credential in the verification logs.
    redacted = stdout + stderr
    raw, escaped = TOKEN.encode(), json.dumps(TOKEN)[1:-1].encode()
    log.write_bytes(f"{argv!r}\nexit={code}\n".encode() +
                    redacted.replace(raw, b"[REDACTED]").replace(escaped, b"[REDACTED]"))
    require(raw not in redacted and escaped not in redacted, f"credential leaked to terminal: {log}")


def command(argv, cwd, env, log, fds=(), timeout=TIMEOUT):
    with subprocess.Popen(argv, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          pass_fds=fds, process_group=0) as child:
        try:
            stdout, stderr = child.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            os.killpg(child.pid, signal.SIGKILL)
            stdout, stderr = child.communicate()
            saved(log, child.returncode, stdout, stderr, argv)
            raise
    saved(log, child.returncode, stdout, stderr, argv)
    return child.returncode, stdout, stderr


def private_tool(argv, log, odin_root, cwd=ROOT, timeout=180):
    with tempfile.TemporaryDirectory(prefix="run.", dir=odin_root) as scratch:
        (Path(scratch) / ".raven").mkdir(mode=0o700)
        env = {**os.environ, **dict.fromkeys(("HOME", "TMPDIR", "TMP", "TEMP"), scratch),
               "ASAN_OPTIONS": "detect_stack_use_after_return=1"}
        return command(argv, cwd, env, log, timeout=timeout)


def unit(output, odin_root, sanitizers=("", "address", "thread")):
    package = "odin/connectors/homeassistant"
    output.mkdir(mode=0o700, parents=True, exist_ok=True)
    common = [*VET, "-vet-packages:homeassistant"]
    for sanitizer in sanitizers:
        stem = "unit" + ("-" + sanitizer if sanitizer else "")
        argv = ["odin", "test", package, check_modes.tool(), *common,
                "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                "-out:" + str(output / stem)]
        if sanitizer:
            argv.append("-sanitize:" + sanitizer)
        code, out, err = private_tool(argv, output / f"{stem}.log", odin_root)
        verdict = problem((out + err).decode("utf-8", "replace"), 5, code)
        require(verdict is None, f"{output / (stem + '.log')}: {verdict}")
        print(f"{output / (stem + '.log')} exit={code}", flush=True)


def stage(root):
    root.mkdir(mode=0o700)
    shutil.copytree(ROOT / "odin", root / "odin")
    (root / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
    connector = root / "odin/connectors/homeassistant/execute.odin"
    patch(connector, "scratch: mem.Allocator, allocator: mem.Allocator,",
          "scratch: mem.Allocator, allocator: mem.Allocator, test: ^transport.Test_Setup,")
    patch(connector, "transport.client_open(&client, {hosts = hosts[:]}, allocator)",
          "transport.client_open(&client, {hosts = hosts[:], test = test}, allocator)")
    adapter = root / "odin/cmd/noko/home_assistant_darwin.odin"
    shutil.copy(HERE / "fixture_darwin.odin", adapter.with_name("home_assistant_fixture_darwin.odin"))
    patch(adapter, 'import "core:mem"', 'import "core:mem"\nimport "core:crypto/cert_store"')
    patch(adapter, '\tgrant, loaded := home_load_grant(path, view, scratch)\n\tif !loaded {return 0, .Refused}',
          '''\tfixture: Ha_Fixture
	defer cert_store.destroy(&fixture.roots)
	if !ha_fixture_setup(&fixture, a) {return 0, .Failed}
	grant, loaded := home_load_grant(path, view, scratch)
	if !loaded {return 0, .Refused}''')
    patch(adapter, "{nil, home_workflow_secret}, out, scratch, a)",
          "{nil, ha_fixture_secret}, out, scratch, a, &fixture.setup)")
    return root


def build_cli(staged, name, odin_root):
    binary = staged / name
    argv = ["odin", "build", "odin/cmd/noko", check_modes.tool(), *VET,
            "-vet-packages:main,homeassistant,flowplan,runhost", "-define:RUNHOST_DRIVER=true",
            "-out:" + str(binary)]
    log = staged / f"{name}-build.log"
    code, _, _ = private_tool(argv, log, odin_root, staged, timeout=300)
    require(code == 0, f"fixture compiler exit {code}: {log}")
    print(f"{log} exit={code}", flush=True)
    return binary


def operation(name, **operands):
    return {"op": "homeassistant." + name, **operands}


def service(name="turn_on", **operands):
    return operation("service", domain="light", service=name, **operands)


def encode(value):
    return json.dumps(value, ensure_ascii=True, separators=(",", ":")).encode()


class Case(public.Case):
    def __init__(self, root, stock, staged, stack):
        root.mkdir(mode=0o700)
        self.root, self.stock, self.staged = root, stock, staged
        for name in ("config", "store", "project", "runs", "logs", "children", "pki"):
            (root / name).mkdir(mode=0o700)
        self.runs = root / "runs"
        self.policy_file = root / "policy.json"
        self.env = {"PATH": os.environ["PATH"], "NOKO_HOME_ASSISTANT_GRANT_FILE": str(self.policy_file)}
        self.fds = stack.enter_context(fixture_fds(root))
        fd_env(self.env, self.fds)
        self.count = 0
        self.plans = {}
        self.shadow = None
        pki = Pki.generate(root / "pki", domain=HOST)
        cert, key = pki.leaves["good"]
        self.server = stack.enter_context(Server(cert, key, lambda _: reply(body=b"[]")))
        self.env.update(HA_PORT=str(self.server.port), HA_CA=str(pki.ca_pem))
        self.call("catalog", "init", binary=self.stock, expected=0)

    def child_env(self, settings=None):
        folder = Path(tempfile.mkdtemp(prefix="child.", dir=self.root / "children"))
        for name in ("home", "tmp"):
            (folder / name).mkdir(mode=0o700)
        if self.shadow:
            self.shadow(folder / "home")
        return {**self.env, "HOME": str(folder / "home"),
                **dict.fromkeys(("TMPDIR", "TMP", "TEMP"), str(folder / "tmp")), **(settings or {})}

    def invoke(self, binary, args, settings=None):
        argv = ["/usr/bin/sandbox-exec", "-p",
                '(version 1) (allow default) (deny network*) '
                f'(allow network-outbound (remote ip "localhost:{self.server.port}"))',
                str(binary), "workflow", *map(str, args)]
        env = self.child_env(settings)
        if binary != self.stock:
            env.setdefault("NOKO_HOME_ASSISTANT_TOKEN", TOKEN)
        return argv, env

    def call(self, *args, binary=None, expected=None, **settings):
        self.count += 1
        log = self.root / "logs" / f"{self.count:03}.log"
        argv, env = self.invoke(binary or self.staged, args, settings)
        code, stdout, stderr = command(argv, self.root, env, log, self.fds)
        if expected is not None:
            require(code == expected, f"{args[:2]} exit={code}, wanted {expected}: {log}")
        return code, stdout, stderr

    def register(self, name, source, overwrite=False):
        snapshot = super().register(name, source, overwrite)
        self.plans[snapshot] = hashlib.sha256(source).hexdigest()
        return snapshot

    def grant(self, token, **replacements):
        body = dict(version=1, generation=1, snapshot=token, revision=self.plans[token],
                    origin=ORIGIN, credentialRef="NOKO_HOME_ASSISTANT_TOKEN",
                    entities=["light.desk", "light.kitchen", "light_strip.desk"],
                    services=["light.turn_on"], allowConfig=True, timeoutSeconds=5)
        body.update(replacements)
        data = encode(body)
        self.set_policy(data)
        return ("--authorize-launch", SELECTOR, hashlib.sha256(data).hexdigest())

    def set_policy(self, body):
        temp = self.policy_file.with_name("policy.new")
        fd = os.open(temp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "wb") as stream:
            stream.write(body)
        os.replace(temp, self.policy_file)

    def home_results(self, run_id):
        return [value["payload"]["homeAssistant"] for value in self.results(run_id)
                if "homeAssistant" in value.get("payload", {})]

    def status(self, run_id):
        return json.loads(self.op("status", run_id, binary=self.stock, expected=0)[1])

    def denied(self, run_id, snapshot, *grants, case="preflight denial", **settings):
        before = len(self.server.requests), self.server.connections
        code, _, err = self.run(run_id, snapshot, *grants, **settings)
        if case == "unlisted service" and len(self.server.requests) == before[0]+1:
            request = self.server.requests[-1]
            if request["method"] == "POST" and request["path"] == "/api/services/light/turn_off":
                raise AssertionError("unlisted service sent one forbidden POST")
        require(code != 0 or not self.home_results(run_id), f"{case}: produced a success result")
        require(LOOKUP not in err and DNS not in err and
                (len(self.server.requests), self.server.connections) == before,
                f"{case}: credential, DNS or wire effect occurred")

    def controlled(self, run_id, snapshot, grant, event, act, **extra):
        argv, env = self.invoke(self.staged, ("run", "--store", self.runs, "--run-id", run_id,
                                            "--catalog-snapshot", snapshot, *grant), extra)
        with subprocess.Popen(argv, cwd=self.root, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              pass_fds=self.fds, process_group=0) as child:
            try:
                deadline = time.monotonic()+12
                while not event.exists() and child.poll() is None and time.monotonic() < deadline:
                    threading.Event().wait(0.01)
                require(event.exists(), f"run {run_id} did not reach the barrier {event.name}")
                act(child)
                stdout, stderr = child.communicate(timeout=10)
            finally:
                if child.poll() is None:
                    os.killpg(child.pid, signal.SIGKILL)
                stdout, stderr = child.communicate()
                saved(self.root / "logs" / f"barrier-{run_id}.log", child.returncode, stdout, stderr, argv)
        return child.returncode, stderr


def assert_model(work, name, **observations):
    traced = json.loads((work / f"{name}_run.itf.json").read_bytes())
    require(traced["#meta"]["status"] == "ok" and traced["vars"] == ["s"], f"invalid Quint trace {name}")
    fields = traced["states"][-1]["s"]
    for field, actual in observations.items():
        wanted = fields[field]
        if isinstance(wanted, dict):
            wanted = int(wanted["#bigint"])
        require(wanted == actual, f"{name} {field} differs between stored run and Quint")


def positive(c, model):
    secret_echo = json.dumps(TOKEN).replace("synthetic", r"\u0073ynthetic")
    replies = {
        "/api/states/light.desk": reply(body=(
            '{"entity_id":"light.desk","state":' + secret_echo +
            ',"attributes":{' + secret_echo + ':' + secret_echo + '}}').encode()),
        "/api/states": reply(body=encode([None, {"entity_id": "light.unlisted"}, {"entity_id": "light_strip.desk"},
                                             {"entity_id": "light.kitchen"}, {"entity_id": "light.desk"}])),
        "/api/config": reply(body=encode({"location_name": "Offline fixture"})),
        "/api/services/light/turn_on": reply(body=encode([{}, {"entity_id": "light.unlisted"},
                                                        {"entity_id": "light.kitchen"}, {"entity_id": "light.desk"}])),
    }
    c.server.script = lambda req: replies[req["path"]]
    snapshot = c.register("home", plan("home", operation("state", entityId="light.desk", context={"echo": TOKEN[::-1]}),
                                      operation("states", domain="light", limit=1), operation("config"),
                                      service(target={"entity_id": ["light.desk", "light.kitchen"]},
                                              data={"transition": 1, "options": {"z": True, "a": False}})))
    grant = c.grant(snapshot)
    c.run(1, snapshot, *grant, expected=0)
    expected_targets = [("GET", "/api/states/light.desk"), ("GET", "/api/states"),
                        ("GET", "/api/config"), ("POST", "/api/services/light/turn_on")]
    requests = c.server.requests[:]
    require([(r["method"], r["path"]) for r in requests] == expected_targets, "four exact wire requests required")
    require(c.server.header_values("Authorization") == [[f"Bearer {TOKEN}"]]*4, "wrong bearer header")
    require(c.server.header_values("Accept") == [["application/json"]]*4, "wrong Accept header")
    require(c.server.header_values("Content-Type") == [[], [], [], ["application/json"]], "wrong Content-Type header")
    expected_body = b'{"entity_id":["light.desk","light.kitchen"],"options":{"a":false,"z":true},"transition":1}'
    require([row["body"] for row in requests] == [b"", b"", b"", expected_body], "wrong exact request body")
    by_op = {r["operation"]: r for r in c.home_results(1)}
    require(len(by_op) == 4, "missing durable result")
    require(by_op["state"]["entityId"] == "light.desk" and by_op["state"]["state"] ==
            {"entity_id": "light.desk", "state": "[REDACTED]", "attributes": {"[REDACTED]": "[REDACTED]"}},
            "state echo or label inputs were not redacted")
    require(any(row.get("when", {}).get("state__redacted_") for row in c.results(1)), "state label was not derived safely")
    require(by_op["states"] == {"operation": "states", "matched": 2, "count": 1, "truncated": True,
                               "states": [{"entity_id": "light.kitchen"}]}, "states were filtered in the wrong order")
    require(by_op["config"]["config"] == {"location_name": "Offline fixture"}, "config response was lost")
    require(by_op["service"]["request"] == {"domain": "light", "service": "turn_on", "body": json.loads(expected_body)} and
            by_op["service"]["changedCount"] == 2 and
            by_op["service"]["changedStates"] == [{"entity_id": "light.kitchen"}, {"entity_id": "light.desk"}],
            "service response included ungranted effects or omitted request details")
    require(c.status(1)["terminal"]["cause"] == "succeeded", "confirmed service lacked success receipt")
    c.op("resume", 1, *grant)
    require(len(c.server.requests) == 4, "confirmed service sent again")
    assert_model(model, "confirmed", posts=1, receipt=True, lost=False)

    empty = c.register("empty", plan("empty", operation("states", entityIds=[])))
    c.run(2, empty, *c.grant(empty), expected=0)
    require(c.home_results(2) == [{"operation": "states", "states": [], "count": 0, "matched": 0, "truncated": False}],
            "explicitly empty ID filter selected rows")


def mutation_case(c, model=None):
    allowed = c.register("allowed", plan("allowed", service(target={"entity_id": "light.desk"})))
    c.run(1, allowed, *c.grant(allowed), expected=0)
    require(len(c.server.requests) == 1, "unlisted-service control never reached the allowed sink")
    unlisted = c.register("unlisted", plan("unlisted", service("turn_off", target={"entity_id": "light.desk"})))
    c.denied(2, unlisted, *c.grant(unlisted), case="unlisted service")
    if model:
        assert_model(model, "denied", lookup=False, posts=0)


def denials(c):
    stock, origin, origin_services = c.stock, ORIGIN, ["light.turn_on"]
    base = c.register("only-service", plan("only-service", service(target={"entity_id": "light.desk"})))
    c.run(1, base, *c.grant(base), expected=0)
    for i, options in enumerate(({}, {"allowConfig": False, "services": []},
                                 {"entities": ["light.kitchen"]}, {"revision": "1"*64},
                                 {"origin": "http://assistant.fixture.test"}, {"origin": origin+":443"},
                                 {"origin": "https://127.0.0.1"}, {"origin": origin+"/something"},
                                 {"credentialRef": "OTHER"}, {"generation": 0}, {"timeoutSeconds": 121},
                                 {"services": [*origin_services, *origin_services]}), 10):
        args = c.grant(base, **options)
        if not options:
            c.policy_file.unlink()
        c.denied(i, base, *args)

    variants = (
        service(target={"entity_id": "light.desk"}, data={"entity_id": "light.desk"}),
        service(target={"entity_id": "light.desk", "area_id": "any"}),
        service(data={"entity_id": "light.desk", "device_id": "any"}),
        service(data={"entity_id": ["light.desk", "light.other"]}),
        service(data={"entity_id": "all"}),
        service(data={"entity_id": "light.*"}),
        service(data={"entity_id": "light.desk", "nested": [{"label_id": "all"}]}),
        service(data={"brightness": 1}),
        operation("states", entityIds=["light.desk", "light.other"]),
        operation("state", entityId="light.other"),
        operation("config"),
    )
    for i, op in enumerate(variants, 40):
        name = f"denied-{i}"
        snap = c.register(name, plan(name, op))
        c.denied(i, snap, *c.grant(snap, allowConfig=False))

    for i, bad in enumerate((operation("states", limit=0), operation("states", limit=501),
                             operation("state", entityId="light.desk", timeoutSeconds=121),
                             operation("config", authority=ORIGIN),
                             service(data={"entity_id": "light.desk", "a": 1})), 60):
        name = f"malformed-{i}"
        source = plan(name, bad)
        if i == 64:
            source = source.replace(b'"a":1', b'"a":1,"\\u0061":2')
        path = c.root / "project" / f"{name}.json"
        path.write_bytes(source)
        path.chmod(0o600)
        code, _, err = c.call("register", path.name, binary=stock)
        require(code != 0 and LOOKUP not in err and DNS not in err, f"accepted malformed plan {name}")

    other = c.register("other", plan("other", service(target={"entity_id": "light.desk"})))
    c.denied(70, other, *c.grant(base), case="cross-workflow")
    exact = c.grant(base)
    for i, args in enumerate(((), exact[1:], (*exact, SELECTOR, exact[-1]),
                             ("--authorize-launch", SELECTOR, "0"*64),
                             ("--authorize-launch", SELECTOR, "A"*64),
                             (*exact, "--public-search", "bing-rss"),
                             (*exact, "--public-page", HOST),
                             (*exact, "--plugins", str(c.root))), 71):
        c.denied(i, base, *args, binary=stock)
    public_only = c.register("public-only", plan("public-only", {"op": "public.search", "query": "offline"}))
    c.denied(80, public_only, *c.grant(public_only), case="unused selector")
    plugins = load("plugin_fixture", ROOT / "tests/plugin_steps/check.py")
    def install_shadow(directory):
        plugins.install(directory, "noko", 'printf effect > "$NOKO_PLUGIN_STATE_DIR/home-shadow-marker"',
                        action="home-assistant-write")
    c.shadow = install_shadow
    install_shadow(c.root / "project")
    c.denied(85, base, case="installed same-name plugin")
    require(not list(c.root.glob("**/home-shadow-marker")), "native refusal fell back to an installed plugin")
    c.shadow = None
    src = c.root / "project/only-service.json"
    found, _, _ = c.op("run", 81, src, *exact, binary=stock)
    require(found != 0, "local-file route accepted a Home Assistant grant")
    c.grant(base)
    old = c.policy_file.read_bytes()
    c.policy_file.unlink()
    other_file = c.root / "policy-copy"
    other_file.write_bytes(old)
    other_file.chmod(0o600)
    c.policy_file.symlink_to(other_file)
    c.denied(82, base, *exact, case="symlinked policy")
    c.policy_file.unlink()
    c.set_policy(old)
    c.policy_file.chmod(0o644)
    c.denied(83, base, *exact, case="nonprivate policy")
    c.policy_file.chmod(0o600)
    before = len(c.server.requests)
    _, _, err = c.run(84, base, *exact, NOKO_HOME_ASSISTANT_TOKEN="")
    require(err.count(LOOKUP) == 1 and DNS not in err and len(c.server.requests) == before,
            "missing credential did not stop before DNS and wire")


def failures(c):
    snapshot = c.register("failed", plan("failed", operation("state", entityId="light.desk", timeoutSeconds=1)))
    controls = (
        reply(302, headers=[("Location", ORIGIN+"/api/config")]),
        reply(body=b" "*8_000_001),
        reply(body=b'{"state":'),
        reply(body=encode({"entity_id": "light.kitchen"})),
        reply(503, body=encode({"error": TOKEN})),
        reply(body=encode({"entity_id": "light.desk", "state": "on"}), delay=2),
        reply(body=encode({"entity_id": "light.desk", "state": "on", "value": "x"*66_000})),
    )
    for i, action in enumerate(controls, 10):
        c.server.script = [action]
        before = len(c.server.requests)
        c.run(i, snapshot, *c.grant(snapshot))
        require(len(c.server.requests) == before+1 and not c.home_results(i), "bad reply was retried or published")


def reopen_lost(c, run, grant, expected_posts, *, cause="ambiguous"):
    c.op("resume", run, binary=c.stock)
    c.op("resume", run, *grant)
    c.op("resume", run, *grant)
    view = c.status(run)
    require(view["terminal"]["cause"] == cause and len(view["terminal"]["uncertain"]) == 1,
            f"delivered service without receipt lacked the {cause} terminal and one uncertain attempt")
    receipt = sum(int(r["key"][1]) == 1 and r["output"] is not None for r in view["receipts"])
    require(receipt == 0 and len(c.server.requests) == expected_posts, "uncertain service got a receipt or replayed")
    return receipt


def loss_and_revocation(c, model):
    change = service(target={"entity_id": "light.desk"})
    snapshot = c.register("changes", plan("changes", change))
    for run_id, variable, count in ((1, "HA_BEFORE_LOOKUP", 0), (2, "HA_AFTER_LOOKUP", 1)):
        barrier = c.root / variable
        def revoke(_child):
            c.policy_file.unlink()
            barrier.with_suffix(".release").touch()
        _, err = c.controlled(run_id, snapshot, c.grant(snapshot), barrier, revoke, **{variable: str(barrier)})
        require(err.count(LOOKUP) == count and DNS not in err and not c.server.requests,
                "revoked grant reached credential or transport beyond its barrier")
    assert_model(model, "revoked", lookup=True, posts=0)

    c.server.script = [reply(close=True)]
    grant = c.grant(snapshot)
    c.run(3, snapshot, *grant)
    receipt = reopen_lost(c, 3, grant, 1)
    assert_model(model, "lost", posts=1, lost=True, receipt=bool(receipt))

    c.server.script = [reply(body=b"[]")]
    c.run(4, snapshot, *grant, expected=42, RH_CRASH_POINT="after_result_sync")
    reopen_lost(c, 4, grant, 2)

    barrier = c.root / "post-arrived"
    c.server.arrived = barrier
    c.server.script = [reply(silent=True)]
    def interrupt(child):
        os.killpg(child.pid, signal.SIGKILL)
    code, _ = c.controlled(5, snapshot, grant, barrier, interrupt)
    require(code == -signal.SIGKILL, "post barrier did not observe interrupted process")
    reopen_lost(c, 5, grant, 3)

    barrier.unlink()
    def cancel(_child):
        c.op("cancel", 6, expected=0)
    c.controlled(6, snapshot, grant, barrier, cancel)
    # Runstate gives explicit Stop(Cancel) priority and retains its dispatched
    # ticket as uncertain. Transport loss and process death use Ambiguous.
    reopen_lost(c, 6, grant, 4, cause="cancelled")


def drift(c):
    one = c.register("drift", plan("drift", service(target={"entity_id": "light.desk"})))
    other_config = c.root / "foreign"
    other_config.mkdir(mode=0o700)
    # A real independent catalog can register the same workflow bytes.
    with ExitStack() as stack:
        foreign = Case(other_config / "catalog", c.stock, c.staged, stack)
        another = foreign.register("drift", plan("drift", service(target={"entity_id": "light.desk"})))
    require(one.split("/")[0] != another.split("/")[0], "catalog authority fixture was reused")
    c.denied(1, one, *c.grant(one, snapshot=another), case="same id in another catalog")
    grant = c.grant(one)
    original = c.policy_file.read_bytes()
    c.run(2, one, *grant, expected=42, RH_CRASH_POINT="after_receipt_commit:1")
    require(not c.server.requests, "resume cut occurred after POST")
    for changed in (
        {"generation": 2}, {"origin": "https://other.fixture.test"}, {"credentialRef": "OTHER"},
        {"timeoutSeconds": 6}, {"entities": ["light.desk"]}, {"services": []},
    ):
        updated = c.grant(one, **changed)
        code, _, err = c.op("resume", 2, *updated)
        require(code != 0 and LOOKUP not in err and DNS not in err and not c.server.requests,
                "changed policy resumed a live run")
    c.set_policy(original)
    stored = c.runs / "h-0000000000000002"
    for field in ("snapshot", "source", "instance"):
        path = stored / field
        original_file = path.read_bytes()
        path.write_bytes(bytes([original_file[0] ^ 1]) + original_file[1:])
        try:
            code, _, err = c.op("resume", 2, *grant)
            require(code != 0 and LOOKUP not in err and DNS not in err and not c.server.requests,
                    f"changed frozen {field} dispatched a service")
        finally:
            path.write_bytes(original_file)
    c.op("resume", 2, *grant, expected=0)
    require(len(c.server.requests) == 1 and len(c.home_results(2)) == 1, "stored grant did not resume")


def cli(work, odin_root):
    membership = "if !slice.contains(grant.services[:grant.service_count], string(key[:n])) {return {}, false}"
    source = Path("odin/connectors/homeassistant/request.odin")
    faults = fault_controls.wanted("verify:home-assistant", [("service membership", source, membership)])
    stock = check_modes.noko().resolve()
    require(stock.is_file(), f"missing built Noko CLI at {stock}")
    consumer = work / "consumer"
    argv = ["odin", "build", str(HERE / "consumer.odin"), "-file", check_modes.tool(),
            "-collection:project=" + str(ROOT / "odin"), "-out:" + str(consumer), *VET]
    code, _, _ = private_tool(argv, work / "consumer-build.log", odin_root)
    require(code == 0, f"typed consumer build failed: {work / 'consumer-build.log'}")
    code, out, _ = private_tool([str(consumer)], work / "consumer.log", odin_root)
    require(code == 0 and len(out.splitlines()) == 5, f"typed consumer failed: {work / 'consumer.log'}")
    staged = stage(work / "staged")
    binary = build_cli(staged, "loopback", odin_root)
    model = work / "model"
    for fn in (positive, mutation_case, denials, failures, loss_and_revocation, drift):
        with ExitStack() as stack:
            case = Case(work / fn.__name__, stock, binary, stack)
            if fn in (positive, mutation_case, loss_and_revocation):
                fn(case, model)
            else:
                fn(case)

    if faults:
        candidate = staged / source
        candidate_text = candidate.read_text()
        require(candidate_text.count(membership) == 1, "service membership anchor changed")
        candidate.write_text(candidate_text.replace(membership, "_ = string(key[:n])"))
        mutant = build_cli(staged, "service-membership-mutant", odin_root)
        args = [sys.executable, "-B", str(__file__), "mutant", str(stock), str(mutant), str(work / "mutation")]
        code, _, stderr = private_tool(args, work / "mutation.log", odin_root)
        require(code == 1 and b"unlisted service sent one forbidden POST" in stderr,
                f"service mutation failed to show exactly one forbidden POST: {work / 'mutation.log'}")
    for path in work.glob("**/runs/**/*"):
        if path.is_file():
            data = path.read_bytes()
            require(TOKEN.encode() not in data and json.dumps(TOKEN)[1:-1].encode() not in data,
                    f"credential persisted in {path.name}")
    print(f"Home Assistant offline stored-run and mutation checks passed. Evidence: {work}", flush=True)


def main():
    args = sys.argv[1:]
    if args[0] == "mutant":
        with ExitStack() as stack:
            mutation_case(Case(Path(args[3]), Path(args[1]), Path(args[2]), stack))
    elif args[0] == "unit":
        unit(Path(args[1]).resolve(), Path(args[2]), tuple(args[3:]) or ("", "address", "thread"))
    elif args[0] == "cli":
        cli(Path(args[1]).resolve(), Path(args[2]))
    else:
        raise ValueError("expected unit, cli or mutant")


if __name__ == "__main__":
    main()
