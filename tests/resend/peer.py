"""Independent TLS peers and private homes for the actual noko executable."""

import contextlib
import errno
import http.server
import json
import os
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
import threading
from dataclasses import dataclass

NOW = 1_800_000_000
API_KEY = "fixture/key-CANARY"
ALT_KEY = "re_environment-CANARY"
DOWNLOAD = "https://download.resend.test"


def compact(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode()


@dataclass(frozen=True)
class Request:
    method: str
    target: str
    host: str
    bearer: str | None
    key: str | None
    body: bytes


@dataclass(frozen=True)
class Response:
    body: bytes = b""
    status: int = 200
    headers: tuple = ()
    drop: bool = False

    @classmethod
    def json(cls, value, status=200):
        return cls(compact(value), status, (("Content-Type", "application/json"),))


class Peer:
    def __init__(self, tls):
        self._lock = threading.Lock()
        self._requests = []
        self.reply = lambda request: Response.json({"fixture": "unexpected"}, 404)
        peer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass

            def respond(self):
                size = int(self.headers.get("Content-Length", "0"))
                request = Request(
                    self.command,
                    self.path,
                    self.headers.get("Host"),
                    self.headers.get("Authorization"),
                    self.headers.get("Idempotency-Key"),
                    self.rfile.read(size),
                )
                with peer._lock:
                    peer._requests.append(request)
                answer = peer.reply(request)
                if answer.drop:
                    self.close_connection = True
                    try:
                        self.connection.shutdown(socket.SHUT_RDWR)
                    except OSError as error:
                        # A cancelled client may already have closed its end.
                        if error.errno != errno.ENOTCONN:
                            raise
                    return
                self.send_response(answer.status)
                self.send_header("Content-Length", str(len(answer.body)))
                self.send_header("Connection", "close")
                for name, value in answer.headers:
                    self.send_header(name, value)
                self.end_headers()
                self.wfile.write(answer.body)
                self.close_connection = True

            do_GET = do_POST = do_PATCH = do_DELETE = respond

        class Server(http.server.ThreadingHTTPServer):
            daemon_threads = False

        self.server = Server(("127.0.0.1", 0), Handler)
        self.server.socket = tls.wrap_socket(self.server.socket, server_side=True)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever)
        self.thread.start()

    def requests(self):
        with self._lock:
            return list(self._requests)

    def close(self):
        self.server.shutdown()
        self.thread.join()
        self.server.server_close()


class Fixture:
    def __init__(self, executable, home, api, sink, cert):
        self.exe = str(Path(executable).resolve(strict=True))
        self.home = home
        self.app = home / ".noko" / "nokoapp"
        self.app.parent.mkdir(mode=0o700)
        self.app.mkdir(mode=0o700)
        self.api, self.sink = api, sink
        self.env = {
            "HOME": str(home),
            "PATH": "/usr/bin:/bin",
            "TMPDIR": str(home),
            "NOKO_RESEND_FIXTURE_HOME": str(home),
            "NOKO_RESEND_FIXTURE_NOW": str(NOW),
            "NOKO_RESEND_FIXTURE_API_PORT": str(api.port),
            "NOKO_RESEND_FIXTURE_DOWNLOAD_PORT": str(sink.port),
            "NOKO_RESEND_FIXTURE_CA": str(cert),
            "OTEL_SDK_DISABLED": "true",
            "RESEND_API_KEY": ALT_KEY,
        }

    def file(self, leaf, contents):
        path = self.app / leaf
        path.write_bytes(contents if isinstance(contents, bytes) else compact(contents))
        path.chmod(0o600)
        return path

    def command(self, *args, code=0, env=None):
        values = self.env | (env or {})
        p = subprocess.run(
            [self.exe, "connector", "resend", *map(str, args)],
            env=values, cwd=self.home, capture_output=True, timeout=40, check=False,
        )
        if p.returncode not in (code if isinstance(code, tuple) else (code,)):
            raise AssertionError(f"unexpected Resend exit {p.returncode}, expected {code}: {p.stderr!r}")
        for token in (API_KEY, ALT_KEY, "fixture%2Fkey-CANARY", "%72e_encodedCANARY", "SINK_SIGNATURE"):
            assert token.encode() not in p.stdout + p.stderr
        return p.stdout

    def operation(self, name, account, *args, **opts):
        return self.command(name, "--account", account, "--grant", name, *args, **opts)

    def key(self, name, value):
        return self.file(f"{name}.key", value.encode())

    def policy(self, alias, role, targets, limits, pin="", subject="tenant-a"):
        st = self.app.stat()
        return {
            "version": 1,
            "owner": {"uid": os.geteuid(), "device": st.st_dev, "inode": st.st_ino},
            "family": "resend",
            "account": alias,
            "subject": subject,
            "role": role,
            "origin": "https://api.resend.com",
            "credentialKind": "webhook-secret" if role == "verifier" else "api-key",
            "downloadOrigin": pin,
            "operations": sorted(limits),
            "targets": {name: sorted(value) if isinstance(value, list) else value
                        for name, value in targets.items()},
            "limits": limits,
        }

    def login(self, policy, key=None, *flags, code=0, env=None):
        alias = policy["account"]
        path = self.file(alias + ".policy.json", policy)
        args = [
            "auth", "login", "--account", alias, "--role", policy["role"],
            "--subject", policy["subject"], "--policy", path,
        ]
        if policy["downloadOrigin"]:
            args += ["--download-origin", policy["downloadOrigin"]]
        if key is not None:
            args += ["--key-file", self.key(alias, key)]
        return self.command(*args, *flags, code=code, env=env)

    def all_requests(self):
        return self.api.requests() + self.sink.requests()

    def inspect_ledgers(self):
        assert all(row.method != "DELETE" for row in self.all_requests())
        assert all(row.host == "api.resend.com" for row in self.api.requests())
        assert all(row.host == "download.resend.test" and row.bearer is None and row.key is None
                   for row in self.sink.requests())


@contextlib.contextmanager
def fixture(executable):
    with tempfile.TemporaryDirectory(prefix="noko-resend-") as temp:
        home = Path(temp).resolve(strict=True)
        config = home / "openssl.cnf"
        config.write_text(
            "[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=extensions\n"
            "[dn]\nCN=api.resend.com\n[extensions]\nbasicConstraints=critical,CA:TRUE\n"
            "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign\n"
            "extendedKeyUsage=serverAuth\nsubjectAltName=DNS:api.resend.com,DNS:download.resend.test\n"
        )
        cert, key = home / "cert.pem", home / "peer.key"
        subprocess.run(
            ["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
             "-days", "1", "-config", str(config), "-keyout", str(key), "-out", str(cert)],
            env={"PATH": "/usr/bin:/bin", "HOME": str(home)},
            capture_output=True, timeout=15, check=True,
        )
        cert.chmod(0o600)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(cert, key)
        with contextlib.ExitStack() as peers:
            api = Peer(tls)
            peers.callback(api.close)
            sink = Peer(tls)
            peers.callback(sink.close)
            case = Fixture(executable, home, api, sink, cert)
            yield case
            case.inspect_ledgers()


def email(recipient="to@example.com"):
    return {"from": "Sender <from@example.com>", "to": recipient, "subject": "Synthetic", "text": "Fixture body"}


def writer_policy(case):
    send_limits = {"bytes": 1048576, "items": 100, "recipients": 50, "attachments": 2, "schedule": 3600}
    return case.policy("writer", "writer", {
        "senders": ["from@example.com"], "recipients": ["to@example.com", "also@example.com"],
        "domains": ["example.com"], "sent": ["scheduled-id"],
    }, {
        "emails.send": send_limits | {"items": 1}, "emails.batch": send_limits,
        "emails.update": {"bytes": 8192, "schedule": 3600},
    })


def writer_args(case, name, payload, *extra, leaf="mail.json"):
    path = case.file(leaf, payload)
    args = ("--input", path, "--read-grant", path)
    if name == "emails.update":
        return (*args, "--id", "scheduled-id", "--state-account", "reader", "--state-grant", "emails.get", *extra)
    return (*args, "--paid-send", *extra)


def approve(case, name, args, *, env=None):
    plan = json.loads(case.operation(name, "writer", *args, "--plan", env=env))
    assert plan["role"] == "writer" and plan["operation"] == name
    assert len(plan["intent"]) == 32 and len(plan["confirmation"]) == 64
    return ("--apply", plan["intent"], "--confirm", plan["confirmation"])
