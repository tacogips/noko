#!/usr/bin/env python3
"""TLS verification of a keyed model fetch against a loopback server.

    tls_check.py CLIENT WORKDIR

The good leaf with the fixture CA succeeds. An unknown CA, a wrong SAN, an
expired leaf and the OS roots must give `tls`, and the server must receive no
HTTP byte, so the key never left the client. Nothing is installed in a trust
store.
"""

from __future__ import annotations

import errno
import pathlib
import socket
import ssl
import subprocess
import sys
import threading
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "provider_transport" / "loopback_tls"))
import pki  # noqa: E402
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from peer import lost_peer  # noqa: E402

BODY = b'{"data":[{"id":"fake-tls-1"}],"has_more":false}'
RESPONSE = (
    b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n"
    + f"Content-Length: {len(BODY)}\r\n\r\n".encode()
    + BODY
)
# One connection's handshake and request together, the plaintext kept of it and
# the errors kept of the whole fixture.
CONNECTION_SECONDS = 10.0
PLAINTEXT_LIMIT = 65536
FAILURES_LIMIT = 8
# The header the verified client must send, as a whole line of its request head.
AUTHORIZATION = b"\r\nAuthorization: Bearer fixture-tls-key\r\n"
# A client run is an ordinary process and gets the ordinary limit.
CLIENT_LIMIT = 1800


class Server:
    """One TLS listener that counts every plaintext byte it was sent.

    Only a complete request head is answered, and `authorized` says that one
    carried the key. A refused handshake and a lost client are expected; any
    other error fails `close`.
    """

    def __init__(self, cert: pathlib.Path, key: pathlib.Path, seconds: float = CONNECTION_SECONDS):
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.load_cert_chain(cert, key)
        self.seconds = seconds
        self.clock = time.monotonic
        self.listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(8)
        self.listener.settimeout(0.1)
        self.port = self.listener.getsockname()[1]
        # Plaintext bytes of all connections, and the most one of them held.
        self.read = 0
        self.longest = 0
        self.authorized = False
        self.connections = 0
        self.replies = 0
        self.failures = []
        self.stopping = threading.Event()
        self.thread = threading.Thread(target=self.serve)
        self.thread.start()

    def fail(self, error):
        if len(self.failures) < FAILURES_LIMIT:
            self.failures.append(repr(error)[:4096])

    def serve(self):
        try:
            while not self.stopping.is_set():
                try:
                    raw, _ = self.listener.accept()
                except TimeoutError:
                    continue
                self.connections += 1
                self.handle(raw)
        except BaseException as error:
            self.fail(error)

    def secure(self, raw, deadline):
        """The TLS connection over `raw`, its handshake done by the deadline."""
        conn = self.context.wrap_socket(raw, server_side=True, do_handshake_on_connect=False)
        try:
            conn.settimeout(self.remaining(deadline))
            conn.do_handshake()
        except BaseException:
            conn.close()
            raise
        return conn

    def remaining(self, deadline):
        left = deadline - self.clock()
        if left <= 0:
            raise TimeoutError("the connection outlived its deadline")
        return left

    def handle(self, raw):
        deadline = self.clock() + self.seconds
        conn = raw
        try:
            try:
                conn = self.secure(raw, deadline)
            except ssl.SSLError:
                return  # the client refused the certificate
            self.exchange(conn, deadline)
        except BaseException as error:
            if not lost_peer(error):
                self.fail(error)
        finally:
            conn.close()

    def exchange(self, conn, deadline):
        request = bytearray()
        while b"\r\n\r\n" not in request:
            conn.settimeout(self.remaining(deadline))
            piece = conn.recv(4096)
            if not piece:
                return
            # Counted before anything can refuse the connection.
            self.read += len(piece)
            if len(piece) > PLAINTEXT_LIMIT - len(request):
                return
            request += piece
            self.longest = max(self.longest, len(request))
        if AUTHORIZATION in request[:request.index(b"\r\n\r\n") + 2]:
            self.authorized = True
        conn.settimeout(self.remaining(deadline))
        conn.sendall(RESPONSE)
        self.replies += 1

    def close(self):
        self.stopping.set()
        self.thread.join(self.seconds + 20)
        self.listener.close()
        if self.thread.is_alive():
            raise SystemExit("tls server: the listener thread did not stop")
        if self.failures:
            raise SystemExit(f"tls server: {self.failures!r}")


class Scripted:
    """A connection that serves `pieces` and then ends; each read costs one second."""

    def __init__(self, pieces, error=None):
        self.pieces = list(pieces)
        self.error = error
        self.now = 0.0
        self.sent = []
        self.closed = False

    def settimeout(self, seconds):
        if seconds <= 0:
            raise SystemExit("a read without a deadline")

    def recv(self, size):
        self.now += 1.0
        if self.pieces:
            return self.pieces.pop(0)
        if self.error is not None:
            raise self.error
        return b""

    def sendall(self, data):
        self.sent.append(data)

    def close(self):
        self.closed = True


def scripted_server(cert, key, handshake=None):
    """A server whose connections are Scripted ones, already past the handshake
    unless `handshake` is the error that ends it."""
    server = Server(cert, key)

    def secure(raw, deadline):
        if handshake is not None:
            raise handshake
        return raw

    server.secure = secure
    return server


def serve_scripted(server, conn):
    server.clock = lambda: conn.now
    server.handle(conn)


def server_controls(cert: pathlib.Path, key: pathlib.Path):
    """Which connections are answered, what is counted and that nothing survives."""
    head = b"GET / HTTP/1.1\r\nHost: a\r\n"
    flood = [b"a" * 32768] * 8
    # Several refused connections on one server: each pieces list, the replies
    # and the bytes read. A flood is read just past the limit, three pieces; a
    # trickle stops at ten seconds.
    server = scripted_server(cert, key)
    conns = []
    total = 0
    try:
        for pieces, read in (([head], len(head)), (flood, 3 * 32768), ([b"G"] * 100, 10), (flood, 3 * 32768),
                             ([head], len(head))):
            conns.append(Scripted(pieces))
            serve_scripted(server, conns[-1])
            total += read
            if server.read != total:
                raise SystemExit(f"server control refused: {server.read} bytes counted, want {total}")
    finally:
        server.close()
    if server.replies or server.authorized or any(c.sent or not c.closed for c in conns):
        raise SystemExit(f"server control refused: {server.replies} replies")
    if server.longest != PLAINTEXT_LIMIT:
        raise SystemExit(f"server control refused: a connection held {server.longest} bytes")
    if server.listener.fileno() != -1 or server.thread.is_alive():
        raise SystemExit("server control refused: the listener or its thread survives")

    # A split request is answered. The key counts only as a line of one
    # complete request, not put together from two connections.
    key_line = AUTHORIZATION[2:]
    for name, connections, replies, authorized in (
        ("split", [[head, b"\r", b"\n"]], 1, False),
        ("split key", [[head, key_line[:9], key_line[9:], b"\r\n"]], 1, True),
        ("key in two connections", [[head + key_line[:9]], [key_line[9:] + b"\r\n"]], 1, False),
        ("key without an end", [[head + key_line]], 0, False),
    ):
        server = scripted_server(cert, key)
        conns = [Scripted(pieces) for pieces in connections]
        try:
            for conn in conns:
                serve_scripted(server, conn)
        finally:
            server.close()
        sent = [piece for conn in conns for piece in conn.sent]
        if server.replies != replies or sent != [RESPONSE] * replies or server.authorized != authorized:
            raise SystemExit(f"server control {name}: {server.replies} replies, key {server.authorized}")
        if not all(conn.closed for conn in conns):
            raise SystemExit(f"server control {name}: left open")

    # What fails the close: an unexpected error, before or after the handshake.
    for name, handshake, error, fails in (
        ("receive EIO", None, OSError(errno.EIO, "receive"), True),
        ("receive reset", None, ConnectionResetError(), False),
        ("TLS error after the handshake", None, ssl.SSLError("late"), True),
        ("handshake refused", ssl.SSLError("unknown ca"), None, False),
        ("handshake EIO", OSError(errno.EIO, "handshake"), None, True),
    ):
        server = scripted_server(cert, key, handshake)
        conn = Scripted([], error)
        serve_scripted(server, conn)
        try:
            server.close()
            failed = False
        except SystemExit:
            failed = True
        if failed != fails or not conn.closed:
            raise SystemExit(f"server control {name}: close failed {failed}")

    # One byte on an unverified connection fails its row, whatever the client said.
    for pieces, rejected in (([b"G"], True), ([], False)):
        server = scripted_server(cert, key)
        conn = Scripted(pieces)
        server.connections = 1
        try:
            serve_scripted(server, conn)
        finally:
            server.close()
        try:
            verdict("unknown_ca", "tls 0", "tls 0", server)
            refused = False
        except SystemExit:
            refused = True
        if refused != rejected:
            raise SystemExit(f"server control verdict {pieces}: rejected {refused}")


def verdict(label: str, got: str, want: str, server: Server):
    """Judge one certificate row from the client's answer and the closed server."""
    if got != want:
        raise SystemExit(f"{label}: got {got!r}, want {want!r}")
    if server.connections < 1:
        raise SystemExit(f"{label}: the server was never reached")
    if label == "good":
        if not server.authorized:
            raise SystemExit("good: the key did not reach the verified server")
    elif server.read:
        raise SystemExit(f"{label}: {server.read} HTTP bytes reached an unverified server")


def fetch(client: str, port: int, ca: str) -> str:
    result = subprocess.run([client, str(port), ca], capture_output=True, text=True, timeout=CLIENT_LIMIT, check=False,
                            env={"PATH": "/usr/bin:/bin"})
    if result.returncode != 0:
        raise SystemExit(f"client failed: {result.returncode} {result.stderr}")
    return result.stdout.strip()


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    client, work = argv[0], pathlib.Path(argv[1])
    work.mkdir(parents=True, exist_ok=True)
    fixture = pki.Pki.generate(work, domain="localhost")
    ca = str(fixture.ca_pem)
    server_controls(*fixture.leaves["good"])
    cases = (
        ("good", "good", ca, "ok 1"),
        ("unknown_ca", "unknown_ca", ca, "tls 0"),
        ("wrong_san", "wrong_san", ca, "tls 0"),
        ("expired", "expired", ca, "tls 0"),
        ("os_roots", "good", "-", "tls 0"),
    )
    for label, leaf, trust, want in cases:
        server = Server(*fixture.leaves[leaf])
        try:
            got = fetch(client, server.port, trust)
        finally:
            server.close()
        verdict(label, got, want, server)
        print(f"tls {label}: {want}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
