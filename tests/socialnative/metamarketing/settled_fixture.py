"""Private Meta provider custody for broker reconciliation fixtures."""
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import socket
import ssl
import subprocess
from threading import Thread


@contextmanager
def settled_peer(root, private, verdict, body_expected, digest, put):
    class Peer(BaseHTTPRequestHandler):
        def do_POST(self):
            assert self.headers["Host"] == "graph.facebook.com"
            assert self.headers["Authorization"] == "Bearer synthetic-token"
            assert self.path == "/v25.0/act_123/campaigns"
            length = int(self.headers["Content-Length"])
            assert length == len(body_expected)
            body = self.rfile.read(length)
            assert body == body_expected
            self.server.sends.append(body)
            receipt = b'{"id":"456"}'
            if len(self.server.sends) == 1 and verdict != "direct":
                # This peer owns the provider fixture state. A terminal
                # refusal leaves the resource unchanged and settles delivery.
                if verdict == "effect":
                    put(private / "affected-resource", receipt)
                audit = {"provider": "private-peer", "ordinal": 1, "method": "POST",
                         "target": self.path, "bodyDigest": digest(body).hex(),
                         "delivery": "committed" if verdict == "effect" else "settledRefusal",
                         "receipt": json.loads(receipt) if verdict == "effect" else None}
                put(private / "settled-audit", json.dumps(audit, separators=(",", ":")).encode())
                self.connection.shutdown(socket.SHUT_RDWR)
                self.close_connection = True
                return
            self.send_response(200)
            self.send_header("Content-Length", str(len(receipt)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(receipt)

        def log_message(self, *_args):
            pass

    cert, key = root / "peer.pem", private / "tls.key"
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                    "-subj", "/CN=meta-broker-fixture",
                    "-addext", "subjectAltName=DNS:graph.facebook.com", "-out", cert, "-keyout", key],
                   cwd=root, capture_output=True, check=True, timeout=20)
    cert.chmod(0o644)
    key.chmod(0o600)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(cert, key)
    with HTTPServer(("127.0.0.1", 0), Peer) as server:
        server.sends = []
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        loop = Thread(target=server.serve_forever)
        loop.start()
        try:
            yield cert, server
        finally:
            server.shutdown()
            loop.join()
