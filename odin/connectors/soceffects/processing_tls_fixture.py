"""Synthetic loopback peer for the native X shared-execution regression."""
import os
import ssl
import subprocess
import sys
import tempfile
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from threading import Thread


INIT = ("POST", "/2/media/upload/initialize", b"", b'{"id":"71"}')
APPEND = ("POST", "/2/media/upload/71/append", b"synthetic-segment", b"{}")
FINALIZE = ("POST", "/2/media/upload/71/finalize", b"", b'{"state":"pending"}')
STATUS = ("GET", "/2/media/upload?media_id=71", b"", b'{"id":"71","state":"succeeded"}')
PUBLISH = ("POST", "/2/tweets", b'{"media":{"media_ids":["71"]}}', b'{"id":"81"}')
PREFIX = [INIT, APPEND, FINALIZE, STATUS]
EXPECTED = PREFIX + [PUBLISH] + PREFIX + PREFIX + PREFIX + [PUBLISH]


class Peer(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def exchange(self):
        self.connection.settimeout(5)
        length = int(self.headers.get("Content-Length", "0"))
        if not 0 <= length <= 1024:
            self.send_error(400)
            return
        request = (self.command, self.path, self.rfile.read(length))
        index = len(self.server.seen)
        self.server.seen.append(request)
        if (index >= len(EXPECTED) or request != EXPECTED[index][:3] or
                self.headers.get("Host") != "api.x.com" or
                self.headers.get("Authorization") != "Bearer synthetic-processing-credential"):
            self.send_error(400)
            return
        reply = EXPECTED[index][3]
        self.send_response(200)
        self.send_header("Connection", "close")
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)
        self.close_connection = True

    do_GET = do_POST = exchange


def main(command):
    if not command:
        raise SystemExit("supply the coordinator's foreground Odin test command")
    with tempfile.TemporaryDirectory(prefix="x-processing-test-") as temp:
        cert, key = Path(temp) / "fixture.pem", Path(temp) / "fixture.key"
        subprocess.run(
            ["openssl", "req", "-x509", "-nodes", "-newkey", "rsa:2048",
             "-subj", "/CN=api.x.com", "-addext", "subjectAltName=DNS:api.x.com",
             "-days", "1", "-keyout", str(key), "-out", str(cert)],
            check=True, capture_output=True, timeout=15,
        )
        with HTTPServer(("127.0.0.1", 0), Peer) as peer:
            peer.seen = []
            tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            tls.load_cert_chain(cert, key)
            peer.socket = tls.wrap_socket(peer.socket, server_side=True)
            server = Thread(target=peer.serve_forever)
            server.start()
            try:
                result = subprocess.run(
                    command, timeout=90, env={
                        **os.environ, "NOKO_X_PROCESSING_TLS_PORT": str(peer.server_port),
                        "NOKO_X_PROCESSING_TLS_CA": str(cert),
                    },
                )
            finally:
                peer.shutdown()
                server.join()
            if result.returncode:
                raise SystemExit(result.returncode)
            if peer.seen != [request[:3] for request in EXPECTED]:
                raise SystemExit(f"unexpected fixture requests: {peer.seen!r}")


if __name__ == "__main__":
    main(sys.argv[1:])
