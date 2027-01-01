"""Exercise the ordinary Threads provider consumer against one local TLS listener."""
import argparse
from dataclasses import dataclass
import json
from pathlib import Path
import socket
from socketserver import TCPServer
import ssl
import sys
from tempfile import TemporaryDirectory
from threading import Condition, Thread

# Reuse the per-child port isolation used by the existing Threads OAuth peer.
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "x"))
from probe import isolated_run


HOST = "graph.threads.com"
APP_QUERY = b"fixture+app%2B%26%3D"
BEARER_QUERY = b"fixture+bearer%2B%2F%25%3F"
DEBUG_APP = b"/v1.0/debug_token?input_token=" + APP_QUERY + b"&access_token=" + APP_QUERY
DEBUG_BEARER = b"/v1.0/debug_token?input_token=" + BEARER_QUERY + b"&access_token=" + APP_QUERY
REFRESH = b"/refresh_access_token?grant_type=th_refresh_token&access_token=" + BEARER_QUERY
FUTURE = 4102444800
SCOPES = ["threads_content_publish", "threads_basic"]
SECRETS = (b"fixture app+&=", b"fixture bearer+/%?", b"fixture renewed+/%?",
           APP_QUERY, BEARER_QUERY)
MAX_HEADER = 8192


def debug_reply(*, app="fixture-app", kind="USER", user="100", expiry=FUTURE, scopes=SCOPES):
    return json.dumps({"data": {"is_valid": True, "app_id": app, "type": kind,
                                "user_id": user, "expires_at": expiry, "scopes": scopes}}).encode()


@dataclass(frozen=True)
class Case:
    name: str
    target: bytes | None = None
    body: bytes | None = None
    status: int = 200
    dial: bool = True
    tls_refused: bool = False


CASES = (
    Case("application", DEBUG_APP, debug_reply(kind="APP")),
    Case("bearer", DEBUG_BEARER, debug_reply()),
    Case("expiry", DEBUG_BEARER, debug_reply()),
    Case("refresh", REFRESH, b'{"access_token":"fixture renewed+/%?","expires_in":3600}'),
    Case("webhook", dial=False),
    Case("mismatched-client", dial=False),
    Case("missing-app", dial=False),
    Case("refresh-wrong-client", dial=False),
    Case("wrong-app", DEBUG_APP, debug_reply(kind="APP", app="other")),
    Case("wrong-subject", DEBUG_BEARER, debug_reply(user="101")),
    Case("wrong-scopes", DEBUG_BEARER, debug_reply(scopes=["threads_basic", "unexpected"])),
    Case("extra-scope", DEBUG_BEARER, debug_reply(scopes=SCOPES + ["unexpected"])),
    Case("wrong-expiry", DEBUG_BEARER, debug_reply(expiry=FUTURE + 1)),
    Case("stale", DEBUG_BEARER, debug_reply(expiry=1)),
    Case("bad-ca", tls_refused=True),
    Case("bad-name", tls_refused=True),
    Case("missing-grant", dial=False),
    Case("cancel-before-write"),
    Case("rejected", REFRESH, b'{"error":{"code":190}}', 401),
    Case("malformed", REFRESH, b'{"access_token":'),
    Case("dropped", REFRESH),
)


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


class Peer(TCPServer):
    def __init__(self, tls):
        self.changed = Condition()
        self.epoch = 0
        self.case = None
        self.accepts = self.handshakes = self.requests = 0
        self.names = []
        self.failed = False
        self.tls = tls
        for config in tls.values():
            config.sni_callback = self.sni
        super().__init__(("127.0.0.1", 0), None)

    def sni(self, _conn, name, _config):
        with self.changed:
            self.names.append(name)
        if name != HOST:
            return ssl.ALERT_DESCRIPTION_UNRECOGNIZED_NAME
        return None

    def service_actions(self):
        with self.changed:
            self.epoch += 1
            self.changed.notify_all()

    def begin(self, case):
        with self.changed:
            require(not self.failed and self.case is None, "unexpected connection between provider cases")
            self.case = case
            self.accepts = self.handshakes = self.requests = 0
            self.names.clear()

    def drain(self):
        with self.changed:
            epoch = self.epoch
            require(self.changed.wait_for(lambda: self.epoch > epoch, timeout=8),
                    "Threads provider peer did not drain")

    def finish(self, case):
        with self.changed:
            require(not self.failed and self.case is case, "Threads provider peer failed for " + case.name)
            require(self.accepts == int(case.dial) and self.names == ([HOST] if case.dial else []),
                    "Threads provider connect or TLS name mismatch for " + case.name)
            if case.dial and not case.tls_refused:
                require(self.handshakes == 1, "Threads provider TLS handshake missing for " + case.name)
            require(self.requests == int(case.target is not None),
                    "Threads provider request count mismatch for " + case.name)
            self.case = None

    def serve(self, conn, case):
        with conn.makefile("rb") as source:
            line = source.readline(MAX_HEADER + 1)
            if not line:
                return
            with self.changed:
                self.requests += 1
            require(case.target is not None and line == b"GET " + case.target + b" HTTP/1.1\r\n",
                    "unexpected request line")
            fields = {}
            remaining = MAX_HEADER - len(line)
            while True:
                line = source.readline(remaining + 1)
                require(0 < len(line) <= remaining and line.endswith(b"\r\n"), "invalid request header")
                remaining -= len(line)
                if line == b"\r\n":
                    break
                name, colon, value = line[:-2].partition(b":")
                require(bool(name and colon), "invalid request field")
                fields.setdefault(name.lower(), []).append(value.strip())
            require(fields.get(b"host") == [HOST.encode()] and b"authorization" not in fields and
                    fields.get(b"content-length", [b"0"]) == [b"0"] and b"transfer-encoding" not in fields,
                    "request authority, credential carriage or body mismatch")
        if case.body is None:
            conn.shutdown(socket.SHUT_RDWR)
            return
        response = (f"HTTP/1.1 {case.status} {'OK' if case.status == 200 else 'Unauthorized'}\r\n"
                    f"Content-Length: {len(case.body)}\r\n"
                    "Content-Type: application/json\r\nConnection: close\r\n\r\n").encode()
        conn.sendall(response + case.body)

    def process_request(self, request, address):
        # Process one connection at a time. The foreground owner drains and joins
        # this worker before closing the listener or deleting the private root.
        with self.changed:
            case = self.case
            self.accepts += 1
        try:
            with request:
                require(case is not None and case.dial and address[0] == "127.0.0.1",
                        "unexpected peer connection")
                request.settimeout(5)
                with self.tls.get(case.name, self.tls["default"]).wrap_socket(
                    request, server_side=True
                ) as conn:
                    with self.changed:
                        self.handshakes += 1
                    self.serve(conn, case)
        except (ssl.SSLError, ConnectionResetError):
            if case is None or not case.tls_refused:
                with self.changed:
                    self.failed = True
        except (RuntimeError, OSError):
            with self.changed:
                self.failed = True

    def handle_error(self, _request, _address):
        # A generic receipt keeps query strings and synthetic secrets out of logs.
        with self.changed:
            self.failed = True


def certificate(openssl, root, label, name):
    cert, key = root / (label + ".pem"), root / (label + ".key")
    result = isolated_run(
        openssl, ("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", f"/CN={name}",
                  "-addext", f"subjectAltName=DNS:{name}", "-days", "1", "-out", cert, "-keyout", key),
        root, None,
    )
    require(result.returncode == 0 and cert.is_file() and key.is_file(), "fixture certificate generation failed")
    config = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    config.load_cert_chain(cert, key)
    return cert, config


def exercise(driver, root, openssl):
    cert, tls = certificate(openssl, root, "peer", HOST)
    wrong_name, wrong_tls = certificate(openssl, root, "wrong-name", "wrong-name.test")
    wrong_ca, _ = certificate(openssl, root, "wrong-ca", HOST)
    with Peer({"default": tls, "bad-name": wrong_tls}) as peer:
        port = peer.server_address[1]
        worker = Thread(target=peer.serve_forever, kwargs={"poll_interval": 0.05})
        worker.start()
        try:
            for case in CASES:
                peer.begin(case)
                home = root / case.name
                home.mkdir(mode=0o700)
                trust = {"bad-name": wrong_name, "bad-ca": wrong_ca}.get(case.name, cert)
                child = isolated_run(driver, (trust, port, case.name), home, port if case.dial else None)
                peer.drain()
                output = child.stdout + child.stderr
                require(all(value not in output for value in SECRETS), "fixture secret escaped diagnostics")
                require(child.returncode == 0 and child.stdout == b"provider case passed\n" and not child.stderr,
                        f"Threads provider consumer failed for {case.name} (exit {child.returncode})")
                peer.finish(case)
            peer.drain()
            require(not peer.failed, "unexpected request after last provider case")
        finally:
            peer.shutdown()
            worker.join()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("driver", type=lambda path: Path(path).resolve(strict=True))
    parser.add_argument("--work-root", required=True, type=Path)
    parser.add_argument("--openssl", default="/usr/bin/openssl", type=Path)
    args = parser.parse_args()
    with TemporaryDirectory(prefix="threads-provider-", dir=args.work_root) as work:
        exercise(args.driver, Path(work).resolve(), args.openssl)
    print(f"Threads provider peer observed {len(CASES)} cases")


if __name__ == "__main__":
    try:
        main()
    except OSError as error:
        sys.exit("Threads provider fixture I/O failure (" + type(error).__name__ + ")")
    except RuntimeError as error:
        sys.exit(str(error))
