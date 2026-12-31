"""Run the Meta recovery test command against synthetic lost and direct POST replies."""

import argparse
from http.server import BaseHTTPRequestHandler, HTTPServer
import os
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
from threading import Thread


class Peer(BaseHTTPRequestHandler):
    def handle_request_bytes(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.server.requests.append(
            (self.command, self.path, self.headers.get("Host"),
             self.headers.get("Authorization"), body)
        )
        self.close_connection = True
        if len(self.server.requests) == 1:
            self.connection.shutdown(socket.SHUT_RDWR)
            return
        response = b'{"id":"456"}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(response)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(response)

    do_POST = do_GET = do_DELETE = handle_request_bytes

    def log_message(self, *_args):
        pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work-root", type=Path, required=True)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("provide the selected Odin test command after --")
    with tempfile.TemporaryDirectory(prefix="meta-recovery-", dir=args.work_root) as folder:
        root = Path(folder).resolve()
        cert, key = root / "peer.pem", root / "peer.key"
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
             "-subj", "/CN=synthetic-meta-recovery",
             "-addext", "subjectAltName=DNS:graph.facebook.com",
             "-keyout", str(key), "-out", str(cert)],
            check=True, capture_output=True, timeout=20,
        )
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(cert, key)
        with HTTPServer(("127.0.0.1", 0), Peer) as server:
            server.socket = tls.wrap_socket(server.socket, server_side=True)
            server.requests = []
            worker = Thread(target=server.serve_forever)
            worker.start()
            try:
                subprocess.run(
                    command,
                    env={**os.environ, "TMPDIR": str(root), "TMP": str(root), "TEMP": str(root),
                         "META_RECOVERY_PEER_CA": str(cert),
                         "META_RECOVERY_PEER_PORT": str(server.server_port)},
                    check=True, timeout=75,
                )
            finally:
                server.shutdown()
                worker.join()
            expected = [("POST", "/v25.0/act_123/campaigns", "graph.facebook.com",
                         "Bearer synthetic-plan-recovery-token", b'{"status":"PAUSED"}')]
            if server.requests != expected * 2:
                raise SystemExit("Unexpected count or bytes at the synthetic Meta peer")


if __name__ == "__main__":
    main()
