"""Run the native Instagram tests with an owned, pinned TLS loopback peer."""

import json
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
from collections import Counter
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlsplit


SESSION = "https://rupload.facebook.com/ig-api-upload/v26.0/456"
OFFLINE_TESTS = (
    "main.instagram_direct_vocabulary",
    "main.instagram_private_signed_imports_and_lease",
    "main.instagram_private_webhook_challenge_and_decode",
    "main.instagram_private_feature_binding",
    "main.instagram_private_upload_continuation",
    "main.instagram_private_upload_range_boundaries",
)


class Peer(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def answer(self, reply):
        data = json.dumps(reply).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)
        self.close_connection = True

    def do_GET(self):
        authority = self.headers["Host"]
        request = urlsplit(self.path)
        query = parse_qs(request.query, strict_parsing=True)
        self.server.calls.append((authority, "GET", request.path))
        if request.path == "/v26.0/123/media":
            if authority == "graph.facebook.com":
                assert self.headers["Authorization"] == "Bearer fixture-facebook"
            else:
                assert authority == "graph.instagram.com"
                assert self.headers["Authorization"] == "Bearer fixture-reader"
                assert query["limit"] == ["2"]
            self.answer({"data": [{"id": "7"}], "paging": {"cursors": {"after": "later"}}})
        elif request.path == "/v26.0/123":
            assert authority == "graph.facebook.com"
            assert self.headers["Authorization"] == "Bearer fixture-facebook"
            self.answer({"id": "123", "username": "fixture"})
        elif request.path == "/v26.0/15":
            assert authority == "graph.facebook.com"
            assert self.headers["Authorization"] == "Bearer fixture-facebook"
            assert query["fields"][0].startswith("messages.limit(2).after(cursor_=){")
            self.answer({"messages": {"data": [{"id": "message"}], "paging": {"cursors": {"after": "later"}}}})
        elif request.path == "/v26.0/instagram_oembed":
            assert authority == "graph.facebook.com"
            assert self.headers["Authorization"] == "Bearer fixture-app"
            assert query == {"url": ["https://www.instagram.com/p/fixture"], "maxwidth": ["640"]}
            self.answer({"html": "<p>fixture</p>"})
        else:
            raise AssertionError(request.path)

    def do_DELETE(self):
        authority = self.headers["Host"]
        self.server.calls.append((authority, "DELETE", self.path))
        assert authority == "graph.instagram.com" and self.path == "/v26.0/123/subscribed_apps"
        assert self.headers["Authorization"] == "Bearer fixture-writer"
        assert int(self.headers.get("Content-Length", 0)) == 0
        self.answer({"success": True})

    def do_POST(self):
        authority = self.headers["Host"]
        length = int(self.headers["Content-Length"])
        self.server.calls.append((authority, "POST", self.path))
        if self.path == "/ig-api-upload/v26.0/456":
            assert authority == "rupload.facebook.com"
            assert self.headers["Authorization"] == "OAuth fixture-upload"
            assert self.headers["file_size"] == "8"
            offset = int(self.headers["offset"])
            expected, take = self.server.prefixes.pop(0)
            assert offset == expected and length == 8 - offset
            retained = self.rfile.read(take)
            assert retained == b"abcdefgh"[offset : offset + take]
            category = "complete" if offset + take == 8 else "settled"
            # This is the independent service-side observation. Returning
            # from exchange closes this attempt even when client bytes remain.
            with self.server.audit.open("ab") as audit:
                audit.write(f"{offset} 8 {length} {retained.decode()} {category}\n".encode())
                audit.flush()
                os.fsync(audit.fileno())
            if category == "settled":
                self.close_connection = True
                self.connection.shutdown(socket.SHUT_RDWR)
            else:
                self.answer({"id": "456", "success": True})
            return

        if self.path in ("/ig-api-upload/v26.0/457", "/ig-api-upload/v26.0/458"):
            container = self.path.rsplit("/", 1)[1]
            expected_length = 65536 if container == "457" else 65537
            assert authority == "rupload.facebook.com"
            assert self.headers["Authorization"] == f"OAuth upload-{container}"
            assert self.headers["offset"] == "0"
            assert self.headers["file_size"] == str(expected_length) and length == expected_length
            assert self.rfile.read(length) == bytes(i % 251 for i in range(length))
            self.answer({"id": container, "success": True})
            return

        assert authority == "graph.instagram.com"
        body = self.rfile.read(length)
        if self.path == "/v26.0/123/media":
            container = {
                "Bearer fixture-writer": "456", "Bearer writer-457": "457", "Bearer writer-458": "458",
            }[self.headers["Authorization"]]
            assert body == b"media_type=REELS&upload_type=resumable"
            self.answer({"id": container, "uri": SESSION.rsplit("/", 1)[0] + "/" + container})
        elif self.path == "/v26.0/123/media_publish":
            if self.headers["Authorization"] == "Bearer writer-457":
                assert body == b"creation_id=457"
                self.close_connection = True
                self.connection.shutdown(socket.SHUT_RDWR)
            else:
                assert self.headers["Authorization"] == "Bearer fixture-writer"
                assert body == b"creation_id=456"
                self.answer({"id": "published"})
        elif self.path == "/v26.0/123/subscribed_apps":
            assert self.headers["Authorization"] == "Bearer fixture-writer"
            assert body == b"subscribed_fields=comments%2Cstory_insights"
            self.answer({"success": True})
        elif self.path == "/v26.0/123/messages":
            assert self.headers["Authorization"] == "Bearer fixture-messaging"
            assert json.loads(body) == {
                "recipient": {"id": "456"},
                "message": {"text": "hello"},
                "tag": "HUMAN_AGENT",
            }
            self.answer({"recipient_id": "456", "message_id": "fixture-message"})
        else:
            raise AssertionError(self.path)


class Fixture(HTTPServer):
    def __init__(self, root):
        super().__init__(("127.0.0.1", 0), Peer)
        self.audit = root / "audit"
        self.calls = []
        self.errors = []
        self.prefixes = [(0, 3), (3, 2), (5, 3)]

    def handle_error(self, request, client_address):
        self.errors.append(sys.exc_info()[1])
        super().handle_error(request, client_address)


def main():
    if len(sys.argv) < 3:
        raise SystemExit("usage: offline.py PRIVATE_RUN_ROOT PINNED_ODIN [MODE_FLAGS...]")
    run_root = Path(sys.argv[1]).resolve(strict=True)
    odin = Path(sys.argv[2]).resolve(strict=True)
    mode = sys.argv[3:] or ["-debug", "-o:none"]
    with tempfile.TemporaryDirectory(prefix="instagram-tls-", dir=run_root) as tmp:
        root = Path(tmp).resolve()
        key, cert = root / "peer.key", root / "peer.pem"
        subprocess.run(
            [
                "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                "-keyout", str(key), "-out", str(cert), "-days", "1",
                "-subj", "/CN=Instagram Offline Fixture",
                "-addext", "subjectAltName=DNS:graph.facebook.com,DNS:graph.instagram.com,DNS:rupload.facebook.com",
            ],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            timeout=30,
        )
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(cert, key)
        with Fixture(root) as server:
            server.socket = tls.wrap_socket(server.socket, server_side=True)
            thread = threading.Thread(target=server.serve_forever)
            thread.start()
            try:
                env = {
                    **os.environ,
                    "HOME": str(root),
                    "TMPDIR": str(root),
                    "TMP": str(root),
                    "TEMP": str(root),
                    "NOKO_INSTAGRAM_TEST_PEM": str(cert),
                    "NOKO_INSTAGRAM_TEST_PORT": str(server.server_port),
                    "NOKO_INSTAGRAM_TEST_AUDIT": str(server.audit),
                }
                result = subprocess.run(
                    [
                        odin, "test", "odin/cmd/noko", *mode, "-vet", "-vet-nil-deref",
                        "-vet-uninitialized", "-vet-atomic-access",
                        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                        "-define:NOKO_INSTAGRAM_TLS_TEST=true",
                        "-define:ODIN_TEST_NAMES=" + ",".join(OFFLINE_TESTS),
                        "-out:" + str(root / "instagram-tests"),
                    ],
                    timeout=180, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                )
                for sentinel in (
                    b"fixture-reader", b"fixture-facebook", b"fixture-app", b"fixture-messaging", b"fixture-writer",
                    b"fixture-upload", b"fixture-challenge-secret", b"fixture-signature-secret",
                ):
                    if sentinel in result.stdout or sentinel in result.stderr:
                        raise AssertionError("native output exposed a synthetic credential")
                sys.stdout.buffer.write(result.stdout)
                sys.stderr.buffer.write(result.stderr)
                result.check_returncode()
            finally:
                server.shutdown()
                thread.join()
            assert not server.errors, server.errors
            assert not server.prefixes, server.prefixes
            assert Counter(server.calls) == {
                ("graph.instagram.com", "GET", "/v26.0/123/media"): 1,
                ("graph.facebook.com", "GET", "/v26.0/instagram_oembed"): 1,
                ("graph.facebook.com", "GET", "/v26.0/123"): 1,
                ("graph.facebook.com", "GET", "/v26.0/123/media"): 1,
                ("graph.facebook.com", "GET", "/v26.0/15"): 1,
                ("graph.instagram.com", "POST", "/v26.0/123/messages"): 1,
                ("graph.instagram.com", "POST", "/v26.0/123/media"): 3,
                ("rupload.facebook.com", "POST", "/ig-api-upload/v26.0/456"): 3,
                ("rupload.facebook.com", "POST", "/ig-api-upload/v26.0/457"): 1,
                ("rupload.facebook.com", "POST", "/ig-api-upload/v26.0/458"): 1,
                ("graph.instagram.com", "POST", "/v26.0/123/media_publish"): 2,
                ("graph.instagram.com", "POST", "/v26.0/123/subscribed_apps"): 1,
                ("graph.instagram.com", "DELETE", "/v26.0/123/subscribed_apps"): 1,
            }, server.calls


if __name__ == "__main__":
    main()
