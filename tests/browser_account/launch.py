#!/usr/bin/env python3
"""Slice A installed acceptance. Run on Darwin with a coordinator-owned CLI.

Usage: python3 -B tests/browser_account/launch.py WORK INSTALLED_NOKO PACKED_HTML
Only owned children, numeric loopback sockets and private synthetic files are
used. The localhost Host spelling is sent to the same owned IPv4 listener.
"""
import argparse
from contextlib import contextmanager
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "local_web"))
import browser_wire as browser
import cli as web

TIMEOUT = 10
USER = "00000000-0000-4000-8000-000000000001"
CANARY = b"slice-a-private-fixture"
SYNTHETIC_TOKEN = "a" * 64
AUTH_FILES = ("credentials.json", "store.lock", "sessions.db")
IMPLICIT = (
    "NOKO_WEB_INSTANCE_WRITES", "NOKO_WEB_INSTANCE_DEFINITION", "NOKO_WEB_INSTANCE_RUNS",
    "NOKO_WORKERS_PROFILE", "NOKO_WORKERS_WRITE_PROFILE", "NOKO_SETTINGS_PROFILE",
    "NOKO_SETTINGS_WRITE_PROFILE", "NOKO_DEVICE_AUTH_ROOT",
)
AUTH = "/api/v1/auth/"
API = "/api/v1/"
EDITOR = API + "workflow-editor/"
INSTANCE = API + "instances/fixture/"
SETTINGS = API + "settings/"
RECEIPT = "r" + "1" * 32
READS = (
    "/overview", API + "bootstrap", API + "workflows", API + "workflows/sources",
    API + "workflows/sources/fixture/definition", API + "instances", INSTANCE[:-1],
    INSTANCE + "environment", INSTANCE + "executions", INSTANCE + "executions/7",
    API + "executions/7", API + "executions/7/evidence", SETTINGS + "workers",
    SETTINGS + "api-keys", SETTINGS + "server/open", EDITOR + "launches/7",
    EDITOR + "runs/7", EDITOR + "runs/7/steps/fixture", EDITOR + "drafts/fixture",
    EDITOR + "receipts/" + RECEIPT, AUTH + "status", AUTH + "unknown",
    API + "account/unknown", API + "account/instances", API + "account/environment",
    "/api/v1/pairing/redeem", "/distributed/v1/worker", EDITOR + "generations/1",
    API + "not-a-route", "/unknown",
)
POSTS = {
    **{AUTH + tail: b"{}" for tail in ("login/options", "logout", "register/finish", "login/finish")},
    AUTH + "register/options": b'{"invitation":"' + b"A" * 43 + b'"}',
    **{AUTH + "device/" + tail: b"{}" for tail in ("start", "info", "poll", "cancel")},
    API + "account/instances": b"{}",
    API + "account/environment": (b'{"identity":"fixture","incarnation":"0123456789abcdef0123456789abcdef",'
                                  b'"instanceRevision":"1"}'),
    INSTANCE + "actions": b'{"generation":"1","action":"start"}',
    **{INSTANCE + tail: b'{"generation":"1"}' for tail in ("runs", "cancel", "reload", "executions/7/cancel")},
    API + "workflows/sources/fixture/editable-copy": b"{}",
    **{EDITOR + tail: b"{}" for tail in (
        "definition", "node-settings", "launches", "drafts", "drafts/fixture/edit",
        "drafts/fixture/save", "drafts/fixture/discard", "recorded-launches/" + RECEIPT,
    )},
    **{SETTINGS + tail: b"{}" for tail in ("workers/start", "workers/stop", "api-keys", "server/open")},
    "/graphql": b'{"query":"{ __typename }"}',
    "/api/v1/pairing/redeem": b"{}",
    "/distributed/v1/worker": b"{}",
}
check = web.check


def private_file(path, data=b""):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as output:
        os.fchmod(output.fileno(), 0o600)
        output.write(data)


def stamp(path):
    status = path.lstat()
    return status.st_dev, status.st_ino


def snapshot(path):
    """Watch names, inode, metadata and content without counting read access."""
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    meta = (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid,
            info.st_nlink, info.st_mtime_ns, info.st_ctime_ns)
    if stat.S_ISLNK(info.st_mode):
        return meta, os.readlink(path)
    if stat.S_ISREG(info.st_mode):
        return meta, path.read_bytes()
    if stat.S_ISDIR(info.st_mode):
        return meta, {entry.name: snapshot(entry) for entry in sorted(path.iterdir())}
    return meta, None


class Fixture(web.Fixture):
    def __init__(self, work, binary, name):
        super().__init__(work, binary, name)
        self.auth = self.root / "auth"
        self.auth.mkdir(mode=0o700)
        self.control = self.state / "serve-control" / "default"
        self.sock = self.control / "control.sock"
        self.empty_path = self.root / "empty-path"
        self.empty_path.mkdir(mode=0o700)
        self.env["PATH"] = str(self.empty_path)
        self.env["OTEL_SDK_DISABLED"] = "true"
        for name, value in self.env.items():
            if name.startswith("XDG_"):
                Path(value).mkdir(mode=0o700)

    def account(self, port, auth=None, origin=None):
        auth = self.auth if auth is None else auth
        origin = f"http://localhost:{port}" if origin is None else origin
        return ("--account-console", "--port", str(port), "--auth-root", str(auth), "--auth-origin", origin)

    def run(self, *args, extra_env=None, timeout=TIMEOUT):
        env = self.env if extra_env is None else {**self.env, **extra_env}
        return subprocess.run([self.binary, *args], env=env, cwd=self.root, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=timeout)

    def auth_unchanged(self, before):
        check(snapshot(self.auth) == before, "auth root changed")
        check(not any(self.auth.glob("sessions.db*")), "session database or sidecar created")


def image(port, *, version=2, origin=None):
    return json.dumps({
        "version": version, "origin": origin or f"http://localhost:{port}",
        "users": [{"id": USER, "name": CANARY.decode(), "enabled": True, "credentials": []}],
    }, separators=(",", ":")).encode()


def refused_launch(fixture, label, args, code, *, extra_env=None):
    result = fixture.run("serve", *args, extra_env=extra_env)
    check(result.returncode == code, f"{label}: expected exit {code}, got {result.returncode}")
    check(not result.stdout and result.stderr.startswith(b"noko serve: error: "),
          f"{label}: expected a diagnostic and no readiness")
    check(CANARY not in result.stderr, f"{label}: diagnostic contains fixture data")


def usage(work, binary, _packed):
    f = Fixture(work, binary, "usage")
    port, other = web.free_ports(2)
    base = f.account(port)
    before = snapshot(f.root)
    for help_flag in ("--help", "-h"):
        result = f.run("serve", "--account-console", help_flag)
        check(result.returncode == 0 and result.stdout.startswith(b"Usage:") and not result.stderr,
              "standalone account help")
    rejected = {
        "nonleading": (*base[1:], base[0]),
        "attached mode": ("--account-console=yes", *base[1:]),
        "mode alone": base[:1],
        "missing port": (base[0], *base[3:]),
        "missing auth root": (*base[:3], *base[5:]),
        "missing origin": base[:-2],
        "missing origin value": base[:-1],
        "attached port": (base[0], f"--port={port}", *base[3:]),
        "attached root": (*base[:3], f"--auth-root={f.auth}", *base[5:]),
        "attached origin": (*base[:5], f"--auth-origin={base[6]}"),
        "duplicate mode": (*base, base[0]),
        "duplicate port": (*base, *base[1:3]),
        "duplicate root": (*base, *base[3:5]),
        "duplicate origin": (*base, *base[5:]),
        "unknown flag": (*base, "--unknown", CANARY.decode()),
        "mixed help": (*base, "--help"),
        "mixed client": (*base, "client"),
        "client first": ("client", *base),
        "mixed quota": (*base, "--graphql-quota-fd", "3"),
        "quota alias": (*base, "--quota"),
        "snapshot": (*base, "--before-snapshot"),
        "attached snapshot": (*base, "--before-snapshot=1"),
        "host alias": (*base, "--host", "127.0.0.1"),
        "ordinary store": (*base, "--store", str(f.auth), "--scope", "user"),
        "ordinary console": (*base, "--console-source", str(f.root / "workflow.json")),
        "ordinary editor": (*base, "--editor-root", str(f.root), "--editor-write"),
        "ordinary GraphQL": (*base, "--graphql-public"),
        "configuration": (*base, "--profile-dir", str(f.root)),
        "future profile": (*base, "--profile", "default"),
        "future store": (*base, "--account-store", str(f.root)),
        "future scope": (*base, "--account-scope", "user"),
        "future reader": (*base, "--account-reader", USER, "fixture"),
        "future bracket": (*base, "--profile", "default", "--account-store", str(f.root),
                           "--account-scope", "user", "--account-reader", USER, "fixture"),
        "wildcard": (*base, "--account-reader", USER, "*"),
        "account alias": ("--account", *base[1:]),
    }
    for value in ("", "0", "80", "01", f"0{port}", f"+{port}", f" {port}", "1a", "１２", "65536",
                  "18446744073709551617"):
        rejected[f"noncanonical port {value!r}"] = f.account(value)
    for value in (f"http://127.0.0.1:{port}", f"http://LOCALHOST:{port}", f"HTTP://localhost:{port}",
                  f"https://localhost:{port}", "http://localhost", f"http://localhost:{other}",
                  f"http://localhost:0{port}", base[6] + "/", base[6] + "?x=1", base[6] + "#x",
                  f"http://user@localhost:{port}"):
        rejected[f"noncanonical origin {value}"] = f.account(port, origin=value)
    for label, args in rejected.items():
        refused_launch(f, label, args, 2)
    for name in IMPLICIT:
        refused_launch(f, name, base, 2, extra_env={name: ""})
    # These ports must pass grammar. The missing auth root stops the launch
    # before it tries to bind any privileged or explicitly numbered port.
    for boundary in (1, 79, 81, 65535):
        refused_launch(f, f"canonical port {boundary} reaches preflight",
                       f.account(boundary, f.root / "absent"), 1)
    check(snapshot(f.root) == before, "usage or help changed private fixture state")


def health(server, host=None):
    web.expect(server.get("/healthz", host=host), 200, web.HEALTH, no_store=False)


@contextmanager
def control_directory(path):
    # The driver is single-threaded here. Child cwd is always set explicitly.
    cwd = os.open(".", os.O_RDONLY)
    try:
        os.chdir(path)
        yield
    finally:
        try:
            os.fchdir(cwd)
        finally:
            os.close(cwd)


def control_unconfigured(f):
    # Private Status(default, fixture), one complete frame. The fixture owns
    # the directory; relative addressing keeps long scratch paths out of sun_path.
    payload = b"\x01\x00\x07default\x07fixture"
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as peer:
        peer.settimeout(TIMEOUT)
        with control_directory(f.control):
            peer.connect("control.sock")
        peer.sendall(len(payload).to_bytes(2, "big") + payload)
        peer.shutdown(socket.SHUT_WR)
        check(web.read_all(peer, limit=4, seconds=TIMEOUT) == b"\x00\x02\x01\x03",
              "private control no longer answers Unconfigured")


def published(f, server, port):
    check(server.port == port, "numeric readiness disagrees with the configured origin")
    web.publication(f, server)
    check(stat.S_ISSOCK(f.sock.lstat().st_mode) and web.mode(f.sock) == 0o600,
          "readiness without the private control socket")
    lock_path = f.control / "control.lock"
    check(web.mode(lock_path) == web.mode(f.state / "serve-web.lock") == 0o600,
          "readiness without private locks")
    with lock_path.open("r+b") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            pass
        else:
            raise AssertionError("published owner does not hold the control lock")
    control_unconfigured(f)
    return stamp(f.record), f.record.read_bytes()


def free_again(port):
    # Binding proves the old listener was released without retry or reattach.
    with socket.socket() as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind(("127.0.0.1", port))
        sock.listen(1)


def stopped(f, server, signum=signal.SIGTERM):
    server.stop(signum)
    check(not os.path.lexists(f.record) and not os.path.lexists(f.sock), "owner left discovery or control behind")
    free_again(server.port)


def deny(server, host, method, target, body=b"", headers=()):
    response = server.get(target, headers, method=method, body=body, host=host)
    try:
        web.expect(response, 404, web.gate("not_found"), head=method == "HEAD")
    except AssertionError as error:
        raise AssertionError(f"{host} {method} {target}: {error}") from None


def public_routes(work, binary, packed):
    f = Fixture(work, binary, "routes")
    port = web.free_port()
    private_file(f.auth / "credentials.json", image(port))
    private_file(f.auth / "store.lock")
    before = snapshot(f.auth)
    with web.Server(f, *f.account(port)) as server:
        record = published(f, server, port)
        numeric, localhost = f"127.0.0.1:{port}", f"localhost:{port}"
        browser.navigate(web, server, packed)
        browser.navigate(web, server, packed, (*browser.NAVIGATION[:2], "Sec-Fetch-Site: same-origin",
                                               f"Origin: http://{numeric}"))
        browser.bare_root(web, server)
        for host in (numeric, localhost):
            health(server, host)
            for target in READS:
                deny(server, host, "GET", target)
            for target, body in POSTS.items():
                deny(server, host, "POST", target, body, ("Content-Type: application/json",))
            # No entity bytes arrive. A protected route must refuse before
            # asking for a body, including no interim Continue response.
            for target in (AUTH + "login/options", API + "account/instances", INSTANCE + "runs", "/graphql"):
                early = server.get(target, ("Content-Type: application/json", "Expect: 100-continue"),
                                   method="POST", host=host, length=len(POSTS[target]))
                web.expect(early, 404, web.gate("not_found"))
            for method in ("PUT", "DELETE"):
                deny(server, host, method, SETTINGS + "api-keys", b"{}", ("Content-Type: application/json",))
            # Extra credentials never elevate route access. These values are
            # synthetic and are intentionally distinct from discovery secrets.
            deny(server, host, "GET", AUTH + "status", headers=("Cookie: noko_session=" + "A" * 43,))
            deny(server, host, "POST", "/graphql", POSTS["/graphql"],
                 ("Content-Type: application/json", f"Authorization: Bearer {SYNTHETIC_TOKEN}"))
            for target in (AUTH + "status?extra=1", API + "account/instances?extra=1",
                           API + "%61uth/status", API + "%77orkflows/sources"):
                deny(server, host, "GET", target)
            health(server, host)
        for headers in (browser.NAVIGATION, (*browser.NAVIGATION[:2], "Sec-Fetch-Site: same-origin",
                                             f"Origin: http://{localhost}")):
            deny(server, localhost, "GET", "/", headers=headers)
        document_refusals(server, packed)
        check((stamp(f.record), f.record.read_bytes()) == record, "traffic changed the publication")
        control_unconfigured(f)
        f.auth_unchanged(before)
        stopped(f, server)
    f.auth_unchanged(before)


def document_refusals(server, packed):
    nav = browser.NAVIGATION
    for index, other in enumerate(("Sec-Fetch-Mode: cors", "Sec-Fetch-Dest: iframe",
                                  "Sec-Fetch-Site: cross-site")):
        missing = nav[:index] + nav[index + 1:]
        for headers in (missing, (*missing, other), (*nav, nav[index].lower())):
            deny(server, None, "GET", "/", headers=headers)
    for origin in ("null", f"http://localhost:{server.port}", "http://example.invalid"):
        deny(server, None, "GET", "/", headers=(*nav, f"Origin: {origin}"))
    for target in ("/?", "/?x=1", "/favicon.ico"):
        deny(server, None, "GET", target, headers=nav)
    deny(server, None, "HEAD", "/", headers=nav)
    for target in ("/%2f", "/../"):
        web.refused(server, server.get(target, nav), 400, "invalid_path")
    for name in (False, "127.0.0.1", "example.invalid"):
        web.refused(server, server.get("/", nav, host=name), 403, "invalid_host")
    web.refused(server, server.get("/", (*nav, f"hOsT: 127.0.0.1:{server.port}")), 403, "invalid_host")
    numeric_origin = f"Origin: http://127.0.0.1:{server.port}"
    for headers, status, error in (
        ((numeric_origin, "oRiGiN: null"), 403, "invalid_origin"),
        (("X-Noko-Profile: default", "X-Riela-Profile: default"), 403, "invalid_profile"),
        (("Authorization: Basic YQ==",), 401, "invalid_bearer"),
        (("Bad Header: value",), 400, "invalid_request"),
        (("Content-Length: 0", "content-length: 1"), 400, "invalid_request"),
        (("Content-Length: 0", browser.CHUNKED), 400, "invalid_request"),
    ):
        web.refused(server, server.get("/", (*nav, *headers)), status, error)
    web.refused(server, server.get("/healthz", method="HEAD"), 405, "method_not_allowed", head=True)
    browser.zero_body_framing(web, server, packed)


def add_acl(f, path):
    rule = "everyone allow search" if path.is_dir() else "everyone allow read"
    result = subprocess.run(["/bin/chmod", "+a", rule, path], env=f.env, cwd=f.root,
                            capture_output=True, timeout=TIMEOUT)
    check(result.returncode == 0, f"could not install fixture ACL on {path.name}")


def unsafe_roots(work, binary, _packed):
    def reject(f, port, label, root, *watch):
        before = [snapshot(path) for path in watch]
        refused_launch(f, label, f.account(port, root), 1)
        check([snapshot(path) for path in watch] == before, f"{label}: auth fixture changed")
        check(not os.path.lexists(f.record) and not os.path.lexists(f.sock),
              f"{label}: left discovery or control behind")

    f = Fixture(work, binary, "missing")
    port = web.free_port()
    missing = f.root / "missing"
    reject(f, port, "missing root", missing, missing, f.auth)
    reject(f, port, "relative root", "auth", f.auth)

    f = Fixture(work, binary, "loose")
    f.auth.chmod(0o755)
    reject(f, port, "loose auth root", f.auth, f.auth)

    f = Fixture(work, binary, "link")
    link = f.root / "link"
    link.symlink_to(f.auth, target_is_directory=True)
    child = f.auth / "child"
    child.mkdir(mode=0o700)
    reject(f, port, "linked root", link, link, f.auth)
    reject(f, port, "linked ancestor", link / "child", link, f.auth)

    f = Fixture(work, binary, "not-dir")
    f.auth.rmdir()
    private_file(f.auth, CANARY)
    reject(f, port, "non-directory root", f.auth, f.auth)

    f = Fixture(work, binary, "state-path")
    reject(f, port, "overlap with intended state", f.state, f.state)
    f.state.mkdir(mode=0o700)
    nested = f.state / "web-auth"
    nested.mkdir(mode=0o700)
    reject(f, port, "equal to state", f.state, f.state)
    reject(f, port, "auth inside state", nested, f.state)
    reject(f, port, "auth containing state", f.home, f.home)

    f = Fixture(work, binary, "intended")
    reject(f, port, "auth containing future state", f.home, f.home)
    check(not f.state.exists(), "preflight created state under the auth root")

    f = Fixture(work, binary, "root-acl")
    add_acl(f, f.auth)
    reject(f, port, "extended ACL on root", f.auth, f.auth)

    for name in AUTH_FILES:
        for fault in ("mode", "hardlink", "symlink", "directory", "fifo", "acl"):
            f = Fixture(work, binary, "file")
            entry, peer = f.auth / name, f.root / "peer"
            data = image(port) if name == "credentials.json" else b""
            if fault == "symlink":
                private_file(peer, data)
                entry.symlink_to(peer)
            elif fault == "directory":
                entry.mkdir(mode=0o700)
            elif fault == "fifo":
                os.mkfifo(entry, 0o600)
            else:
                private_file(entry, data)
                if fault == "mode":
                    entry.chmod(0o644)
                elif fault == "hardlink":
                    os.link(entry, peer)
                else:
                    add_acl(f, entry)
            reject(f, port, f"{name} {fault}", f.auth, f.auth, peer)

    for label, data in (
        ("malformed credentials", CANARY),
        ("incompatible credentials", image(port, version=1)),
        ("credentials for another origin", image(port, origin="http://localhost:1")),
    ):
        f = Fixture(work, binary, "image")
        private_file(f.auth / "credentials.json", data)
        reject(f, port, label, f.auth, f.auth)


def occupied(work, binary, _packed):
    f = Fixture(work, binary, "busy-port")
    before = snapshot(f.auth)
    with socket.socket() as busy:
        busy.bind(("127.0.0.1", 0))
        busy.listen(1)
        port = busy.getsockname()[1]
        refused_launch(f, "occupied loopback", f.account(port), 1)
        with socket.create_connection(("127.0.0.1", port), timeout=TIMEOUT) as client:
            busy.settimeout(TIMEOUT)
            owner, _ = busy.accept()
            with owner:
                client.sendall(b"x")
                check(owner.recv(1) == b"x", "failed bind displaced the incumbent listener")
    check(not f.record.exists() and not f.sock.exists(), "failed bind published")
    f.auth_unchanged(before)

    f = Fixture(work, binary, "incumbent")
    before = snapshot(f.auth)
    port, alternate = web.free_ports(2)
    with web.Server(f, *f.account(port)) as server:
        record = published(f, server, port)
        control = stamp(f.sock)
        for label, competing_port in (("same listener", port), ("same control on another listener", alternate)):
            refused_launch(f, label, f.account(competing_port), 1)
            check((stamp(f.record), f.record.read_bytes()) == record and stamp(f.sock) == control,
                  f"{label}: displaced the incumbent")
            health(server)
            control_unconfigured(f)
            f.auth_unchanged(before)
        free_again(alternate)
        stopped(f, server, signal.SIGINT)
    f.auth_unchanged(before)

    for name in ("lock", "socket", "record", "malformed"):
        f = Fixture(work, binary, "stale")
        port, stale_port = web.free_ports(2)
        for directory in (f.state, f.control.parent, f.control):
            directory.mkdir(mode=0o700)
        if name == "record":
            path = f.record
            private_file(path, (f'{{"host":"127.0.0.1","pid":{os.getpid()},"port":{stale_port},'
                                f'"probe_token":"{SYNTHETIC_TOKEN}"}}').encode())
        elif name == "malformed":
            path = f.record
            private_file(path, CANARY)
        elif name == "socket":
            path = f.sock
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as peer:
                with control_directory(f.control):
                    peer.bind(path.name)
            path.chmod(0o600)
        else:
            path = f.control / "control.lock"
            private_file(path)

        original = snapshot(path)
        before = snapshot(f.auth)
        if name == "lock":
            with path.open("r+b") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                refused_launch(f, "held control lock without a published record", f.account(port), 1)
        else:
            refused_launch(f, f"stale {name}", f.account(port), 1)
        check(snapshot(path) == original, f"stale {name} was modified or removed")
        check(path == f.record or not os.path.lexists(f.record), "refusing stale control published a record")
        check(path == f.sock or not os.path.lexists(f.sock), "failed election left a control socket")
        free_again(port)
        f.auth_unchanged(before)


def swap_records(record, alternate):
    # Atomically substitute the name and retain both identities, without a
    # transient missing record or a hard link that changes the link count.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    if rename(os.fsencode(record), os.fsencode(alternate), 0x2) != 0:  # RENAME_SWAP
        raise OSError(ctypes.get_errno(), "atomic fixture record swap")


def no_reply(peer):
    try:
        first = peer.recv(1)
    except ConnectionResetError:
        return
    check(first == b"", "lost owner sent reply bytes")


def no_admission(server, request):
    try:
        with socket.create_connection(("127.0.0.1", server.port), timeout=TIMEOUT) as peer:
            peer.sendall(request)
            no_reply(peer)
    except (ConnectionRefusedError, ConnectionResetError, BrokenPipeError):
        pass


def loss(work, binary, _packed):
    for restore in (True, False):
        f = Fixture(work, binary, "loss")
        port = web.free_port()
        before = snapshot(f.auth)
        with web.Server(f, *f.account(port)) as server:
            original = published(f, server, port)
            other = f.state / "fixture-replacement"
            # Equal bytes force identity checking. A separate run with foreign
            # bytes checks that exact-record cleanup preserves the replacement.
            replacement = original[1] if restore else original[1] + b"\n"
            private_file(other, replacement)
            other_id = stamp(other)
            with socket.create_connection(("127.0.0.1", port), timeout=TIMEOUT) as peer:
                browser.pending_document(web, peer, server)
                check(server.process.poll() is None, "owner exited before replacement cut")
                with (f.state / "serve-web.lock").open("r+b") as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                    swap_records(f.record, other)
                check(stamp(f.record) == other_id and stamp(other) == original[0], "replacement cut identity")
                try:
                    peer.sendall(b"0\r\n\r\n")
                except (ConnectionResetError, BrokenPipeError):
                    pass
                no_reply(peer)
            request = f"GET /healthz HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n".encode()
            no_admission(server, request)
            check((stamp(f.record), f.record.read_bytes()) == (other_id, replacement),
                  "lost owner removed or changed the replacement")
            if restore:
                with (f.state / "serve-web.lock").open("r+b") as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                    swap_records(f.record, other)
                check((stamp(f.record), f.record.read_bytes()) == original, "fixture did not restore the exact pin")
                print(f"owner still running at restoration: {server.process.poll() is None}", flush=True)
                no_admission(server, request)
                no_admission(server, browser.request(port))
            # Loss may finish teardown on its own. If still draining, request
            # shutdown and wait for a terminal status within the same budget.
            if server.process.poll() is None:
                server.process.send_signal(signal.SIGTERM)
            out, err = server.process.communicate(timeout=TIMEOUT)
            code = server.process.returncode
            diagnostic_ok = not err if code == 0 else err.startswith(b"noko serve: error: ")
            check(code in (0, 1) and not out and diagnostic_ok and CANARY not in err,
                  f"authority-loss process exit {code}")
            check(not os.path.lexists(f.sock), "lost owner left a control socket")
            free_again(port)
            if restore:
                check(not f.record.exists() or (stamp(f.record), f.record.read_bytes()) == original,
                      "cleanup modified the restored record")
            else:
                check((stamp(f.record), f.record.read_bytes()) == (other_id, replacement),
                      "cleanup modified the foreign record")
            print(f"authority-loss terminal status {code} (restored={restore})", flush=True)
        f.auth_unchanged(before)


def ordinary(work, binary, packed):
    f = Fixture(work, binary, "ordinary")
    before = snapshot(f.auth)
    with web.Server(f, "--port", "0") as server:
        published(f, server, server.port)
        health(server)
        browser.navigate(web, server, packed)
        browser.bare_root(web, server)
        web.bootstrap(server, "default")
        web.probes(f)
        web.expect(server.get("/overview"), 200, web.OVERVIEW_EMPTY)
        web.expect(server.get(AUTH + "status"), 503, web.AUTH_503)
        stopped(f, server, signal.SIGINT)
    f.auth_unchanged(before)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path, help="existing private, ACL-free coordinator scratch directory")
    parser.add_argument("installed_noko", type=Path, help="exact installed Darwin CLI artifact")
    parser.add_argument("packed_html", type=Path, help="reviewed packed numeric browser document")
    args = parser.parse_args()
    check(sys.platform == "darwin", "the installed Slice A launch fixture requires Darwin")
    work = args.work.resolve(strict=True)
    installed = args.installed_noko.resolve(strict=True)
    check(installed.is_file() and os.access(installed, os.X_OK), "expected an executable installed CLI")
    packed = args.packed_html.read_bytes()
    check(0 < len(packed) <= 15360, "packed numeric document exceeds its byte contract")
    with tempfile.TemporaryDirectory(prefix="account-a.", dir=work) as scratch:
        scratch = Path(scratch).resolve(strict=True)
        install = scratch / "relocated-install" / "bin"
        install.mkdir(mode=0o700, parents=True)
        relocated = install / "noko"
        shutil.copy2(installed, relocated)
        digest = hashlib.sha256(installed.read_bytes()).hexdigest()
        check(hashlib.sha256(relocated.read_bytes()).hexdigest() == digest, "relocation changed the CLI")
        print(f"installed CLI sha256 {digest}  packed document sha256 {hashlib.sha256(packed).hexdigest()}",
              flush=True)
        for case in (usage, unsafe_roots, public_routes, occupied, loss, ordinary):
            case(scratch, relocated, packed)
            print(f"ok Slice A {case.__name__}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
