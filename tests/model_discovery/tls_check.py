#!/usr/bin/env python3
"""TLS verification of a keyed model fetch against a loopback server.

    tls_check.py CLIENT WORKDIR

The good leaf with the fixture CA succeeds. An unknown CA, a wrong SAN, an
expired leaf and the OS roots must give `tls`, and the server must receive no
HTTP byte, so the key never left the client. Nothing is installed in a trust
store.
"""

from __future__ import annotations

import pathlib
import socket
import ssl
import subprocess
import sys
import threading

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "provider_transport" / "loopback_tls"))
import pki  # noqa: E402

BODY = b'{"data":[{"id":"fake-tls-1"}],"has_more":false}'
RESPONSE = (
    b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n"
    + f"Content-Length: {len(BODY)}\r\n\r\n".encode()
    + BODY
)


class Server:
    """One TLS listener that keeps every plaintext byte it was sent."""

    def __init__(self, cert: pathlib.Path, key: pathlib.Path):
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.load_cert_chain(cert, key)
        self.listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(8)
        self.listener.settimeout(0.1)
        self.port = self.listener.getsockname()[1]
        self.received = bytearray()
        self.connections = 0
        self.stopping = threading.Event()
        self.thread = threading.Thread(target=self.serve)
        self.thread.start()

    def serve(self):
        while not self.stopping.is_set():
            try:
                raw, _ = self.listener.accept()
            except TimeoutError:
                continue
            self.connections += 1
            raw.settimeout(5)
            try:
                with self.context.wrap_socket(raw, server_side=True) as conn:
                    request = bytearray()
                    while b"\r\n\r\n" not in request:
                        piece = conn.recv(4096)
                        if not piece:
                            break
                        request += piece
                        self.received += piece
                    if request:
                        conn.sendall(RESPONSE)
            except (OSError, ssl.SSLError):
                raw.close()

    def close(self):
        self.stopping.set()
        self.thread.join(10)
        self.listener.close()


def fetch(client: str, port: int, ca: str) -> str:
    result = subprocess.run([client, str(port), ca], capture_output=True, text=True, timeout=60, check=False,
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
        if got != want:
            raise SystemExit(f"{label}: got {got!r}, want {want!r}")
        if server.connections < 1:
            raise SystemExit(f"{label}: the server was never reached")
        if label == "good":
            if b"Authorization: Bearer fixture-tls-key\r\n" not in server.received:
                raise SystemExit("good: the key did not reach the verified server")
        elif server.received:
            raise SystemExit(f"{label}: {len(server.received)} HTTP bytes reached an unverified server")
        print(f"tls {label}: {want}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
