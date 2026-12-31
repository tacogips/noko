"""Live browser document and read parity checks for the ordinary CLI host.

The mounts case supplies the existing fixture and server owners. Requests are
raw loopback HTTP, and the settings open URL is consumed without a desktop.
"""

import json
import shutil
import socket
from urllib.parse import urlsplit

import browser_asset
from browser_replay import reducer_source
from wire import parse, read_all

NAVIGATION = ("Sec-Fetch-Mode: navigate", "Sec-Fetch-Dest: document", "Sec-Fetch-Site: none")
CHUNKED = "Transfer-Encoding: chunked"
CONTINUE = b"HTTP/1.1 100 Continue\r\n\r\n"
REQUEST_HEAD_MAX = 32 * 1024
REQUEST_HEADERS_MAX = 100
HEAD_MAX = 1024
FRAME_MAX = 16_384
OPEN = "/api/v1/settings/server/open"
KEYS = "/api/v1/settings/api-keys"
EMPTY_KEYS = b'{"requireClientKey":true,"revision":0,"keys":[]}'
PROFILE = "team"
WORKFLOW = "browser-demo"
INSTANCE = "browser-instance"
SESSION = "7"


def compact(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True).encode()


def request(port, headers=NAVIGATION, *, host=None):
    lines = ["GET / HTTP/1.1", f"Host: {host or f'127.0.0.1:{port}'}", *headers]
    return ("\r\n".join(lines) + "\r\n\r\n").encode("ascii")


def document(cli, raw, packed):
    head, separator, body = raw.partition(b"\r\n\r\n")
    cli.check(separator and len(head) + len(separator) <= HEAD_MAX, "browser reply header framing")
    cli.check(0 < len(body) <= browser_asset.LIMIT and len(raw) <= FRAME_MAX, "browser reply byte limits")
    wire = browser_asset.document(body, "installed HTTP response")
    expected = (
        "HTTP/1.1 200 OK\r\n"
        "Content-Type: text/html; charset=utf-8\r\n"
        f"Content-Length: {len(body)}\r\n"
        "Connection: close\r\n"
        "X-Content-Type-Options: nosniff\r\n"
        "X-Frame-Options: DENY\r\n"
        "Referrer-Policy: no-referrer\r\n"
        "Cache-Control: no-store\r\n"
        "Content-Security-Policy: default-src 'none'; base-uri 'none'; form-action 'none'; "
        "frame-ancestors 'none'; object-src 'none'; connect-src 'self'; "
        f"script-src '{browser_asset.csp(wire.script)}'; style-src '{browser_asset.csp(wire.style)}'"
    ).encode("ascii")
    cli.check(head == expected, "browser reply headers and inline CSP hashes")
    cli.check(body == packed, "installed response differs from the compiled application asset")
    return wire


def navigate(cli, server, packed, headers=NAVIGATION, *, host=None, body=b""):
    with socket.create_connection(("127.0.0.1", server.port), timeout=30) as peer:
        peer.sendall(request(server.port, headers, host=host) + body)
        return document(cli, read_all(peer, limit=FRAME_MAX), packed)


def bare_root(cli, server):
    cli.expect(server.get("/"), 404, cli.gate("not_found"))
    cli.expect(server.get("/", method="HEAD"), 404, cli.gate("not_found"), head=True)


def navigation_refusals(cli, server, packed):
    # A complete refusal must retain the JSON envelope and leave the host usable.
    def refused(response, status, code, *, head=False):
        cli.refused(server, response, status, code, head=head)
        bare_root(cli, server)

    authority = f"127.0.0.1:{server.port}"
    origin = f"Origin: http://{authority}"
    for i, extra in enumerate(("Sec-Fetch-Mode: cors", "Sec-Fetch-Dest: iframe", "Sec-Fetch-Site: cross-site")):
        other = NAVIGATION[:i] + NAVIGATION[i + 1:]
        for headers in (other, (*other, extra), (*NAVIGATION, NAVIGATION[i].lower())):
            refused(server.get("/", headers), 404, "not_found")
    for value in ("null", f"http://localhost:{server.port}", "http://example.test"):
        refused(server.get("/", (*NAVIGATION, f"Origin: {value}")), 404, "not_found")
    refused(server.get("/", NAVIGATION, host=f"localhost:{server.port}"), 404, "not_found")
    refused(server.get("/", NAVIGATION, host=False), 403, "invalid_host")
    absent_port = 1 if server.port != 1 else 2
    refused(server.get("/", NAVIGATION, host=f"127.0.0.1:{absent_port}"), 403, "invalid_host")
    for headers, status, code in (
        ((f"hOsT: {authority}",), 403, "invalid_host"),
        ((origin, "oRiGiN: null"), 403, "invalid_origin"),
        (("X-Noko-Profile: default", "X-Riela-Profile: default"), 403, "invalid_profile"),
        (("Authorization: Basic YQ==",), 401, "invalid_bearer"),
        (("Bad Header: value",), 400, "invalid_request"),
        (("Content-Length: 0", "content-length: 1"), 400, "invalid_request"),
        (("Content-Length: 0", CHUNKED), 400, "invalid_request"),
    ):
        refused(server.get("/", (*NAVIGATION, *headers)), status, code)

    for target in ("/?", "/?x=1", "/favicon.ico", "/nope"):
        refused(server.get(target, NAVIGATION), 404, "not_found")
    for target in ("/%2f", "/../"):
        refused(server.get(target, NAVIGATION), 400, "invalid_path")
    refused(server.get("/", NAVIGATION, method="HEAD"), 404, "not_found", head=True)
    for method in ("POST", "PUT", "DELETE", "OPTIONS"):
        refused(server.get("/", (*NAVIGATION, "Expect: 100-continue"), method=method, length=1),
                405, "method_not_allowed")
    refused(server.get("/graphql", NAVIGATION), 405, "method_not_allowed")
    cli.expect(server.get("/api/v1/not-a-route", NAVIGATION), 404, cli.API_404)
    cli.expect(server.get("/api/v1/auth/status", NAVIGATION), 503, cli.AUTH_503)
    padding = tuple(f"X-Pad-{i}: x" for i in range(REQUEST_HEADERS_MAX - 1 - len(NAVIGATION)))
    navigate(cli, server, packed, (*NAVIGATION, *padding))
    refused(server.get("/", (*NAVIGATION, *padding, "X-Over: 1")), 431, "headers_too_large")
    overhead = len(request(server.port, (*NAVIGATION, "X-Pad: ")))
    pad = "a" * (REQUEST_HEAD_MAX - overhead)
    navigate(cli, server, packed, (*NAVIGATION, "X-Pad: " + pad))
    refused(server.get("/", (*NAVIGATION, "X-Pad: " + pad + "a")), 431, "headers_too_large")
    navigate(cli, server, packed)


def zero_body_framing(cli, server, packed):
    navigate(cli, server, packed, (*NAVIGATION, "Content-Length: 0", "Expect: 100-continue"))
    navigate(cli, server, packed, (*NAVIGATION, CHUNKED), body=b"0\r\n\r\n")
    cli.refused(server, server.get("/", (*NAVIGATION, "Expect: 100-continue"), length=1), 413, "body_too_large")
    cli.refused(server, server.get("/", NAVIGATION, body=b"x"), 413, "body_too_large")

    chunked = request(server.port, (*NAVIGATION, CHUNKED))
    fixed = request(server.port, (*NAVIGATION, "Content-Length: 0"))
    for data, finish, status, code in (
        (chunked + b"1\r\n", False, 413, "body_too_large"),
        (chunked + b"1\r\nx\r\n0\r\n\r\n", False, 413, "body_too_large"),
        (chunked + b"zz\r\n", False, 400, "invalid_request_body"),
        (chunked + b"0\r\n\r", True, 400, "invalid_request_body"),
        (chunked + b"0\r\n\r\n" + fixed, False, 400, "invalid_request_body"),
        (fixed + fixed, False, 400, "invalid_request_body"),
    ):
        cli.refused(server, cli.exchange(server.port, data, finish=finish), status, code)

    # Force admission before sending the terminal chunk, then check the whole reply.
    with socket.create_connection(("127.0.0.1", server.port), timeout=30) as peer:
        pending_document(cli, peer, server)
        peer.sendall(b"0\r\n\r\n")
        document(cli, read_all(peer, limit=FRAME_MAX), packed)


def pending_document(cli, peer, server):
    peer.sendall(request(server.port, (*NAVIGATION, CHUNKED, "Expect: 100-continue")))
    with peer.makefile("rb", buffering=0) as reader:
        cli.check(reader.readline(len(CONTINUE)) + reader.readline(2) == CONTINUE,
                  "browser request needs the interim response before its body")


def interrupt(cli, server):
    with socket.create_connection(("127.0.0.1", server.port), timeout=30) as peer:
        pending_document(cli, peer, server)
        server.stop()
        cli.expect(parse(read_all(peer, limit=FRAME_MAX)), 503, cli.gate("Server stopping"))


def default_mount(cli, fixture, packed):
    with cli.Server(fixture, "--port", "0") as server:
        record = fixture.record.read_bytes()
        probe = cli.publication(fixture, server)
        token = cli.bootstrap(server, "default")
        cli.check(probe != token, "browser fixture token independence")
        bare_root(cli, server)
        wire = navigate(cli, server, packed)
        # The receipt validates source and packed inputs together. Compare the
        # application replay extractor directly with the installed reducer bytes.
        metadata = browser_asset.check()
        cli.check(wire.reducer == reducer_source().encode("utf-8") and
                  browser_asset.sha256(wire.reducer) == metadata["reducer"],
                  "installed reducer differs from the application replay reducer")
        reload_headers = (*NAVIGATION[:2], "Sec-Fetch-Site: same-origin",
                          f"Origin: http://127.0.0.1:{server.port}")
        navigate(cli, server, packed, reload_headers)
        navigation_refusals(cli, server, packed)
        zero_body_framing(cli, server, packed)
        cli.expect(server.get("/overview"), 200, cli.OVERVIEW_EMPTY)
        cli.probes(fixture)
        bare_root(cli, server)
        cli.check(cli.bootstrap(server, "default") == token and fixture.record.read_bytes() == record,
                  "browser traffic changed the default host publication")
        port = server.port
        interrupt(cli, server)
    cli.check(not fixture.record.exists(), "browser interruption left a publication")
    return port, token


def console_data(cli, fixture):
    store, runs = fixture.root / "instances", fixture.root / "runs"
    for path in (store, runs):
        fixture.private_dir(path)
    source = fixture.root / f"{WORKFLOW}.json"
    plan = {"format": "noko-local-v1", "id": WORKFLOW, "entryStepId": "s",
            "nodes": [{"id": "n", "kind": "literal", "text": cli.CANARY}],
            "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}
    fixture.private_file(source, compact(plan))
    where = ("--store", str(store), "--profile", PROFILE, "--scope", "user")

    def instance(verb, *args):
        result = fixture.run("instance", verb, *where, *args)
        cli.check(result.returncode == 0 and not result.stderr, f"browser fixture instance {verb}")
        return json.loads(result.stdout)

    created = instance("create", "--identity", INSTANCE, "--workflow", WORKFLOW, "--definition", str(source),
                       "--display-name", "Browser fixture", "--if-revision", "0")
    current = instance("show", "--identity", INSTANCE)
    cli.check(current == created and instance("list") == {"hasMore": False, "instances": [current]},
              "browser fixture instance list/show parity")
    cli.check((current["identity"], current["workflowId"], current["profile"]) == (INSTANCE, WORKFLOW, PROFILE),
              "browser fixture instance identity")
    validated = fixture.run("workflow", "validate", "--file", str(source))
    cli.check(validated.returncode == 0 and not validated.stderr, "browser fixture source validation")
    summary = json.loads(validated.stdout)
    cli.check((summary["revision"], summary["instance"]) == (current["workflowRevision"], current["planInstance"]),
              "browser fixture source differs from the instance binding")
    result = fixture.run("workflow", "run", "--store", str(runs), "--run-id", SESSION, str(source))
    cli.check(result.returncode == 0, "browser fixture literal workflow failed")
    journal = runs / f"{int(SESSION):016x}" / "journal"
    # The birth header is revision 1 and every committed journal frame adds one.
    frames, remainder = divmod(journal.stat().st_size - 224, 1088)
    cli.check(frames > 0 and remainder == 0, "browser fixture committed journal framing")
    receipt = {"sessionId": SESSION, "sessionRevision": str(frames + 1), "status": "succeeded"}
    args = ("--store", str(store), "--scope", "user", "--console-source", str(source),
            "--console-runs", str(runs), "--console-run", SESSION, INSTANCE)
    return args, current, receipt, plan, (source, store, runs)


def read_parity(cli, server, instance, receipt, plan):
    rows = {"profile": instance["profile"], "revision": 2}
    identity = {"identity": instance["identity"], **rows}
    source = {"sourceId": plan["id"], "workflowId": instance["workflowId"]}
    detail = compact({**identity, "workflowId": instance["workflowId"], **receipt})
    base = f"/api/v1/instances/{INSTANCE}"
    for path, payload in (
        ("/overview", cli.OVERVIEW_EMPTY),
        ("/api/v1/workflows/sources",
         compact({**rows, "directories": [], "discovered": [source], "projectDirectories": [], "repositories": []})),
        (f"/api/v1/workflows/sources/{WORKFLOW}/definition",
         compact({**rows, **source, "nodes": len(plan["nodes"]), "steps": len(plan["steps"]),
                  "edges": len(plan["transitions"])})),
        (f"{base}/executions", compact({**identity, "executions": [receipt]})),
        (f"{base}/executions/{SESSION}", detail),
        (f"/api/v1/executions/{SESSION}", detail),
        (f"{base}/environment", compact({**identity, "environmentVariables": [],
                                         "instanceRevision": instance["revision"]})),
    ):
        headers = () if path == "/overview" else (f"X-Noko-Profile: {PROFILE}",)
        cli.expect(server.get(path, headers), 200, payload)
        cli.expect(server.get(path), 200, payload)
    cli.expect(server.get(f"{base}/executions", ["X-Noko-Profile: default"]), 409,
               b'{"error":{"code":"profile_or_instance_conflict","message":"Select the current profile and instance."}}')


def settings_open(cli, server, packed, token, writable):
    authority = f"127.0.0.1:{server.port}"
    origin = f"http://{authority}"
    read_headers = (f"Origin: {origin}", f"X-Noko-Profile: {PROFILE}", f"X-Noko-CSRF: {token}")
    keys_status = 404 if writable is None else 200
    keys = cli.API_404 if writable is None else EMPTY_KEYS
    cli.expect(server.get(KEYS, read_headers), keys_status, keys)
    opened = server.get(OPEN, (*read_headers, "Content-Type: application/json", "X-Noko-Settings-Write: 1"),
                        method="POST", body=b"{}")
    if writable is None:
        cli.expect(opened, 404, cli.API_404)
    elif writable:
        cli.expect(opened, 200, compact({"enabled": True, "url": origin}))
        target = urlsplit(json.loads(opened[2])["url"])
        cli.check(target.scheme == "http" and target.netloc == authority and not target.path and
                  not target.query and not target.fragment, "settings open URL differs from live numeric origin")
        navigate(cli, server, packed, host=target.netloc)
    else:
        cli.expect(opened, 403, cli.gate("settings_forbidden"))
    cli.expect(server.get(KEYS, read_headers), keys_status, keys)
    bare_root(cli, server)


def data_bytes(roots):
    return {path: path.read_bytes() for root in roots
            for path in ([root] if root.is_file() else root.rglob("*")) if path.is_file()}


def journey(cli, work, binary):
    fixture = cli.Fixture(work, binary, "browser-wire")
    install = fixture.root / "bin"
    fixture.private_dir(install)
    fixture.binary = str(shutil.copy2(binary, install / "noko"))
    packed = browser_asset.ASSET.read_bytes()
    old_port, old_token = default_mount(cli, fixture, packed)
    args, instance, receipt, plan, roots = console_data(cli, fixture)
    saved_data = data_bytes(roots)
    owner = cli.Owner(fixture.binary, fixture.root, fixture.env)
    owner.adopt()
    owner.create_profile(PROFILE)
    owner.switch_profile(PROFILE)
    with cli.reserved_ports(1) as (configured,):
        owner.http(configuredPort=configured, isEnabled=True)
        owner_image = owner.root / ".profiles"
        saved_image = owner_image.read_bytes()
        ports = [port for port in cli.free_ports(4) if port != old_port][:3]
        for bound, writable in zip(ports, (None, False, True), strict=True):
            if writable is False:
                fixture.env["NOKO_SETTINGS_PROFILE"] = PROFILE
            if writable:
                fixture.env["NOKO_SETTINGS_WRITE_PROFILE"] = PROFILE
            with cli.Server(fixture, "--port", str(bound), "--profile", PROFILE, "--profile-dir", str(owner.root),
                            *args) as server:
                cli.publication(fixture, server)
                record = fixture.record.read_bytes()
                token = cli.bootstrap(server, PROFILE, configured=configured, revision=owner.revision)
                cli.check(token != old_token and server.port == bound, "browser host restart identity")
                cli.expect(server.get("/", NAVIGATION, host=f"127.0.0.1:{old_port}"),
                           403, cli.gate("invalid_host"))
                navigate(cli, server, packed)
                db = fixture.state / "web-settings" / PROFILE / "settings.db"
                cli.check(db.is_file() == (writable is not None), "settings store presence differs from mount")
                saved_db = data_bytes((db.parent,))
                settings_open(cli, server, packed, token, writable)
                read_parity(cli, server, instance, receipt, plan)
                cli.probes(fixture)
                cli.check(cli.bootstrap(server, PROFILE, configured=configured, revision=owner.revision) == token,
                          "settings open or browser reads changed bootstrap")
                cli.check(fixture.record.read_bytes() == record and data_bytes((db.parent,)) == saved_db and
                          owner_image.read_bytes() == saved_image and data_bytes(roots) == saved_data,
                          "settings open or browser reads changed durable state")
                old_token, old_port = token, server.port
                server.stop()
            cli.check(not fixture.record.exists(), "browser settings host left a publication")
