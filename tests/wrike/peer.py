"""Private loopback TLS fixture used by the native Wrike CLI journeys."""

import contextlib
import errno
import http.server
import json
import os
import pathlib
import select
import socket
import ssl
import subprocess
import tempfile
import threading
import urllib.parse

HOST = "www.wrike.com"
TENANT = "tenant-fixture"
TOKEN = "wrike-fixture-bearer"
DROP = object()


class OversizedBody(bytes):
    """The client may refuse this response after reading Content-Length."""


def private(path, data):
    path.write_bytes(data)
    path.chmod(0o600)
    return path


def entry(op, kind, name, *, items=None, pages=None, limit=1024 * 1024, sink=None):
    listing = op.endswith(".list")
    right = {"operation": op, "target": {"kind": kind, "id": name},
             "maxItems": items if items is not None else (200 if listing else 1),
             "maxPages": pages if pages is not None else (10 if listing else 1),
             "maxBytes": limit}
    if sink:
        facts = sink.parent.stat()
        right["sink"] = {"path": str(sink), "device": facts.st_dev, "inode": facts.st_ino}
    return right


def row(identifier, **fields):
    return {"id": identifier, "accountId": TENANT, **fields}


class Peer:
    def __init__(self, work, responder):
        self.reply = responder
        self.calls = []
        self.errors = []
        self.lock = threading.Lock()
        root = work / "fixture-ca"
        key = work / "fixture-key"
        csr = work / "fixture-csr"
        cert = work / "fixture-cert"
        ext = work / "fixture-ext"
        ext.write_text(
            "subjectAltName=DNS:www.wrike.com,DNS:app-eu.wrike.com,DNS:app-us2.wrike.com\n"
            "extendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n"
        )

        def openssl(*args):
            subprocess.run(["/usr/bin/openssl", *map(str, args)], cwd=work,
                           stdin=subprocess.DEVNULL, capture_output=True, check=True, timeout=30)

        openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", 2,
                "-subj", "/CN=Noko Wrike local test CA", "-keyout", work / "fixture-ca-key", "-out", root)
        openssl("req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=www.wrike.com", "-keyout", key, "-out", csr)
        openssl("x509", "-req", "-in", csr, "-CA", root, "-CAkey", work / "fixture-ca-key",
                "-set_serial", 1, "-days", 2, "-extfile", ext, "-out", cert)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(cert, key)
        self.ca = root

        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_args):
                pass

            def do_GET(self):
                self.handle_request()

            do_POST = do_PUT = do_DELETE = do_GET

            def handle_request(self):
                lines = urllib.parse.urlsplit(self.path)
                size = int(self.headers.get("Content-Length", "0"))
                assert 0 <= size <= 200_000
                raw = self.rfile.read(size)
                request = (self.command, lines.path, urllib.parse.parse_qs(lines.query),
                           urllib.parse.parse_qs(raw.decode("ascii"), keep_blank_values=True),
                           self.headers.get("Authorization"), self.headers.get("Host"))
                try:
                    with owner.lock:
                        owner.calls.append(request)
                        answer = owner.reply(request)
                    if answer is DROP:
                        self.close_connection = True
                        try:
                            self.connection.shutdown(socket.SHUT_RDWR)
                        except OSError as error:
                            if error.errno != errno.ENOTCONN:
                                raise
                        return
                    status, body = answer
                    media = "application/json"
                    if isinstance(body, tuple):
                        media, payload = body
                    else:
                        payload = body if isinstance(body, bytes) else json.dumps(body).encode()
                    self.send_response(status)
                    self.send_header("Content-Type", media)
                    self.send_header("Content-Length", str(len(payload)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    try:
                        self.wfile.write(payload)
                    except (BrokenPipeError, ConnectionResetError):
                        if not isinstance(payload, OversizedBody):
                            raise
                        self.close_connection = True
                except Exception as error:
                    with owner.lock:
                        owner.errors.append(error)
                    self.close_connection = True

        self.server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        self.server.socket = ctx.wrap_socket(self.server.socket, server_side=True)
        self.thread = threading.Thread(target=self.server.serve_forever)
        self.thread.start()

    @property
    def port(self):
        return self.server.server_port

    def count(self):
        with self.lock:
            return len(self.calls)

    def close(self):
        self.server.shutdown()
        self.thread.join(timeout=10)
        self.server.server_close()
        assert not self.thread.is_alive()
        assert not self.errors, self.errors


class CLI:
    def __init__(self, binary, work, peer):
        self.binary, self.work = str(binary), work
        self.home = work / "home"
        self.home.mkdir(mode=0o700)
        (self.home / ".noko").mkdir(mode=0o700)
        self.root = self.home / ".noko" / "nokoapp"
        self.root.mkdir(mode=0o700)
        self.env = {
            "HOME": str(self.home), "PATH": "/usr/bin:/bin", "LC_ALL": "C",
            "TMPDIR": str(work), "TMP": str(work), "TEMP": str(work),
            "NOKO_WRIKE_TEST_PORT": str(peer.port), "NOKO_WRIKE_TEST_CA": str(peer.ca),
        }

    def call(self, *args, expected=0, result=True, env=None, pass_fds=()):
        cmd = [self.binary, *map(str, args)]
        run = subprocess.run(cmd, cwd=self.work, env=self.env | (env or {}), pass_fds=pass_fds,
                             stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
        codes = expected if isinstance(expected, tuple) else (expected,)
        assert run.returncode in codes, (cmd[1:], run.returncode, run.stdout, run.stderr)
        assert TOKEN.encode() not in run.stdout and TOKEN.encode() not in run.stderr
        return json.loads(run.stdout) if result else run.stdout

    def wrike(self, *args, **opts):
        return self.call("connector", "wrike", *args, **opts)

    def op(self, op, account, *args, **opts):
        return self.wrike(op, "--account", account, "--grant", op, *args, **opts)

    def policy(self, alias, role, rights, *, kind="token", scope=None, host=HOST):
        info = self.root.stat()
        policy = {"version": 1, "family": "wrike", "account": alias, "subject": TENANT,
                  "owner": {"uid": info.st_uid, "device": info.st_dev, "inode": info.st_ino},
                  "role": role, "origin": f"https://{host}",
                  "scope": scope or {"reader": "wsReadOnly", "writer": "wsReadWrite", "admin": "amReadWriteGroup"}[role],
                  "credential": {"kind": kind}, "rights": sorted(rights, key=lambda r: (
                      r["operation"], r["target"]["kind"], r["target"]["id"]))}
        if kind == "oauth":
            policy["credential"]["clientId"] = "fixture-client"
        return private(self.root / (alias + ".policy"), json.dumps(policy).encode())

    def login(self, alias, role, rights, *, host=HOST, scope=None, token=TOKEN, expected=0):
        path = self.policy(alias, role, rights, host=host, scope=scope)
        return self.wrike("auth", "login", "--host", host, "--role", role, "--account", alias,
                          "--policy", path.name, env={"WRIKE_ACCESS_TOKEN": token}, expected=expected,
                          result=expected == 0)

    def oauth(self, alias, callback, *, expected=0, extra_env=None):
        args = ["connector", "wrike", "auth", "login", "--host", HOST, "--role", "reader",
                "--account", alias, "--policy", alias + ".policy"]
        env = self.env | {"WRIKE_API_CLIENT_ID": "fixture-client", "WRIKE_GATEWAY_API_CLIENT_ID": "ignored-client",
                          "WRIKE_API_CLIENT_SECRET": "fixture-client-secret"} | (extra_env or {})
        with subprocess.Popen([self.binary, *args], cwd=self.work, env=env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                ready, _, _ = select.select([child.stdout], [], [], 8)
                assert ready, "OAuth never offered its loopback URL"
                url = child.stdout.readline().decode().strip()
                parsed = urllib.parse.urlsplit(url)
                assert parsed[:3] == ("https", HOST, "/oauth2/authorize/v4"), url
                info = urllib.parse.parse_qs(parsed.query)
                assert info["client_id"] == ["fixture-client"]
                assert info["code_challenge_method"] == ["S256"]
                assert len(info["state"][0]) == len(info["code_challenge"][0]) == 43
                redirect = urllib.parse.urlsplit(info["redirect_uri"][0])
                assert redirect.hostname == "127.0.0.1" and redirect.path == "/callback"
                target = "/callback?" + urllib.parse.urlencode(callback(info["state"][0]))
                with socket.create_connection((redirect.hostname, redirect.port), timeout=5) as peer:
                    peer.sendall(f"GET {target} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".encode())
                    assert peer.recv(4096).startswith(b"HTTP/1.1 ")
                stdout, stderr = child.communicate(timeout=15)
                assert child.returncode == expected, (stdout, stderr)
                assert TOKEN.encode() not in stdout + stderr
                return info, json.loads(stdout) if expected == 0 else stderr
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=10)


@contextlib.contextmanager
def fixture(binary, responder):
    with tempfile.TemporaryDirectory(prefix="wrike-accept-", dir=os.environ.get("NOKO_WRIKE_TMP")) as tmp:
        work = pathlib.Path(tmp).resolve()
        peer = Peer(work, responder)
        try:
            yield CLI(pathlib.Path(binary).resolve(), work, peer), peer
        finally:
            peer.close()
