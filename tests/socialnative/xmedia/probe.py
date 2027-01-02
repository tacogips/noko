#!/usr/bin/env python3
"""Check one X media upload against a private loopback HTTPS peer."""

import argparse
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import re
import ssl
import subprocess
import tempfile
from threading import Thread


class Peer(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        self.server.observed.append(
            (self.path, self.headers["Host"], self.headers["Authorization"],
             self.headers["Content-Type"], body)
        )
        payload = b'{"data":{"id":"71","media_key":"3_71"}}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(payload)
        self.close_connection = True


def check_request(observed):
    assert len(observed) == 1, observed
    path, host, credential, content_type, body = observed[0]
    assert (path, host, credential) == (
        "/2/media/upload", "api.x.com", "Bearer synthetic-media-fixture"
    )
    match = re.fullmatch(r"multipart/form-data; boundary=(noko-[a-f0-9]{64})",
                         content_type, re.IGNORECASE)
    assert match, content_type
    boundary = match[1].encode()

    def part(name, value):
        return (b"--" + boundary
                + b'\r\nContent-Disposition: form-data; name="' + name
                + b'"\r\n\r\n' + value + b"\r\n")

    assert body == (
        part(b"media_category", b"tweet_image")
        + part(b"media_type", b"image/png")
        + part(b"shared", b"false")
        + part(b"additional_owners", b"")
        + b"--" + boundary
        + b'\r\nContent-Disposition: form-data; name="media"; filename="wire.png"'
        + b"\r\nContent-Type: image/png\r\n\r\nsynthetic-upload\r\n--"
        + boundary + b"--\r\n"
    ), body


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--driver", required=True, type=lambda p: Path(p).resolve())
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="xmedia-tls-") as folder:
        root = Path(folder)
        cert, key = root / "cert.pem", root / "key.pem"
        subprocess.run(
            ["openssl", "req", "-x509", "-nodes", "-newkey", "rsa:2048",
             "-subj", "/CN=api.x.com", "-addext", "subjectAltName=DNS:api.x.com",
             "-days", "1", "-keyout", str(key), "-out", str(cert)],
            check=True, capture_output=True, timeout=20,
        )
        with HTTPServer(("127.0.0.1", 0), Peer) as peer:
            peer.observed = []
            tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            tls.load_cert_chain(certfile=cert, keyfile=key)
            peer.socket = tls.wrap_socket(peer.socket, server_side=True)
            runner = Thread(target=peer.serve_forever)
            runner.start()
            try:
                subprocess.run(
                    [args.driver, "peer", cert, str(peer.server_port)], check=True, timeout=40
                )
            finally:
                peer.shutdown()
                runner.join()
            check_request(peer.observed)


if __name__ == "__main__":
    main()
