#!/usr/bin/env python3
"""Exercise native X request selection and durable delivery with a TLS peer."""
import argparse
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
from threading import Lock, Thread


class Peer(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def end_headers(self):
        self.send_header("Connection", "close")
        self.close_connection = True
        super().end_headers()

    def log_message(self, *_args):
        pass

    def exchange(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        with self.server.lock:
            self.server.requests.append(
                (self.command, self.headers["Host"], self.path, body,
                 self.headers["Authorization"])
            )
            reply = self.server.reply
            if self.server.pages is not None:
                reply = self.server.pages.get(self.path.split("?")[0])
        if isinstance(reply, bytes):
            self.send_response(200)
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            try:
                for byte in reply:
                    self.wfile.write(b"1\r\n" + bytes([byte]) + b"\r\n")
                self.wfile.write(b"0\r\n\r\n")
            except (BrokenPipeError, ConnectionResetError, ssl.SSLError):
                pass
            return
        if reply is None:
            self.connection.shutdown(socket.SHUT_RDWR)
            self.close_connection = True
            return
        self.send_response(200)
        payload = json.dumps(reply).encode()
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    do_GET = do_POST = do_DELETE = exchange


def exercise(driver, session, cert, peer):
    def invoke(*args):
        return subprocess.run(
            [driver, str(session), str(cert), str(peer.server_port), *args],
            check=True, capture_output=True, text=True, timeout=15,
        ).stdout.splitlines()

    def wire():
        with peer.lock:
            result = peer.requests[:]
            peer.requests.clear()
        assert all(host == "api.x.com" and token == "Bearer synthetic-x"
                   for _, host, _, _, token in result), result
        return [(method, path, body) for method, _, path, body, _ in result]

    def reply(value):
        with peer.lock:
            peer.reply = value

    invoke("setup")
    account = ("account_me", "--account", "xr", "--grant", "account_me", "--select", "id")
    reply({"data": {"id": "9", "username": "synthetic", "privateFixture": "hidden"}})
    got = invoke(*account)
    assert got[0].startswith("0 Complete ")
    assert json.loads(got[1]) == {"id": "9"}
    assert wire() == [
        ("GET", "/2/users/me?user.fields=id%2Cname%2Cusername%2Ccreated_at%2Cdescription%2C"
                "location%2Curl%2Cverified%2Cprofile_image_url%2Cpublic_metrics", b"")
    ]

    effect = ("create_post", "--account", "xw", "--grant", "create_post", "--select", "id",
              "--arguments", '{"text":"Synthetic"}')
    assert invoke(*effect[:-1], '{"text":"one","t\\u0065xt":"two"}', "--plan")[0].startswith("2 Invalid ")
    assert wire() == []
    planned = invoke(*effect, "--plan")
    assert planned[0] == "0 Complete 0 true", planned
    approval = json.loads(planned[1])
    apply = ("--apply", approval["intent"], "--confirm", approval["confirm"])
    assert wire() == []
    changed = invoke(*effect[:-1], '{"text":"Changed"}', *apply)
    assert changed[0].startswith("2 Denied "), changed
    assert wire() == []
    reply({"data": {"id": "42", "text": "Synthetic", "privateFixture": "hidden"}})
    completed = invoke(*effect, *apply)
    assert completed[0] == "0 Complete 1 true", completed
    assert json.loads(completed[2]) == {"id": "42"}
    assert wire() == [("POST", "/2/tweets", b'{"text":"Synthetic"}')]
    status = (*effect[:5], "--status", approval["intent"])
    assert invoke(*status)[0] == "0 Complete 1 true"
    assert invoke(*effect, *apply)[0] == "0 Complete 1 true"
    assert wire() == []

    list_op = ("delete_list", "--account", "xw", "--grant", "delete_list",
               "--select", "deleted", "--arguments", '{"listId":"a/b"}')
    approval = json.loads(invoke(*list_op, "--plan")[1])
    reply(None)
    lost = invoke(*list_op, "--apply", approval["intent"], "--confirm", approval["confirm"])
    assert lost[0].startswith("1 Unknown "), lost
    assert wire() == [("DELETE", "/2/lists/a%2Fb", b"")]
    assert invoke(*list_op[:5], "--status", approval["intent"])[0].startswith("1 Unknown ")
    replaced = json.loads(invoke(*list_op, "--plan")[1])
    assert invoke(*list_op, "--apply", replaced["intent"], "--confirm",
                  replaced["confirm"])[0].startswith("1 Unknown ")
    assert wire() == []

    related = ("follow_list", "--account", "xw", "--grant", "follow_list", "--select", "following",
               "--arguments", '{"listId":"a/b"}', "--reader-account", "xr")
    assert invoke(*related, "--reader-grant", "posts", "--plan")[0].startswith("2 Invalid ")
    assert wire() == []
    reply({"data": {"id": "9"}})
    assert invoke(*related, "--reader-grant", "account_me", "--plan")[0].startswith("0 Complete ")
    assert wire() == [("GET", "/2/users/me?user.fields=id", b"")]

    with peer.lock:
        peer.pages = {
            "/2/users/me": {"data": {"id": "9"}},
            "/2/users/9/following": {"data": [{"id": "7"}, {"id": "8"}]},
            "/2/users/7/tweets": {"data": [
                {"id": "56", "text": "promoted", "created_at": "2026-06-23T03:15:00Z",
                 "promoted_metrics": {"impression_count": 5}},
                {"id": "58", "text": "hidden", "created_at": "2026-06-23T03:14:00Z",
                 "public_metrics": {"impression_count": 0}, "rawFixture": "provider-only"},
            ]},
            "/2/users/8/tweets": {"data": [
                {"id": "58", "text": "duplicate", "created_at": "2026-06-23T03:14:00Z"},
            ]},
        }
    timeline = invoke(
        "following_timeline", "--account", "xr", "--grant", "following_timeline",
        "--arguments", '{"maxUsers":2,"maxResults":2,"maxResultsPerUser":5}',
        "--select", "id,promotionStatus,metrics",
    )
    assert timeline[0].startswith("0 Complete "), timeline
    selected = json.loads(timeline[1])
    assert len(selected["posts"]) == 1 and selected["posts"][0]["id"] == "58", selected
    metrics = selected["posts"][0]["metrics"]
    assert metrics["impressionCount"] == 0 and metrics["repostCount"] is None, selected
    assert "provider-only" not in timeline[1] and "hidden" not in timeline[1]
    assert [(m, path.split("?")[0]) for m, path, _ in wire()] == [
        ("GET", "/2/users/me"), ("GET", "/2/users/9/following"),
        ("GET", "/2/users/7/tweets"), ("GET", "/2/users/8/tweets"),
    ]
    with peer.lock:
        peer.pages = None
    reply(b"\r\n" + '{"data":{"id":"42","text":"à","privateFixture":"hidden"}}'.encode() + b"\r\n")
    streamed = invoke("stream.sample", "--account", "xr", "--grant", "stream.sample",
                      "--arguments", '{"maxEvents":1}', "--select", "id,text")
    assert json.loads(streamed[0]) == {"id": "42", "text": "à"}
    assert streamed[1] == "0 1 Exhausted", streamed
    assert [(m, path.split("?")[0]) for m, path, _ in wire()] == [
        ("GET", "/2/tweets/sample/stream")
    ]


def main():
    cli = argparse.ArgumentParser()
    cli.add_argument("--driver", required=True, type=lambda path: str(Path(path).resolve()))
    args = cli.parse_args()
    with tempfile.TemporaryDirectory(prefix="noko-x-offline-") as temp:
        root = Path(temp).resolve()
        session = root / "private"
        session.mkdir(mode=0o700)
        cert, key = root / "ca.pem", root / "key.pem"
        subprocess.run(
            ["openssl", "req", "-x509", "-nodes", "-newkey", "rsa:2048",
             "-subj", "/CN=api.x.com", "-addext", "subjectAltName=DNS:api.x.com",
             "-days", "1", "-keyout", str(key), "-out", str(cert)],
            check=True, capture_output=True,
        )
        with HTTPServer(("127.0.0.1", 0), Peer) as peer:
            tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            tls.load_cert_chain(certfile=cert, keyfile=key)
            peer.socket = tls.wrap_socket(peer.socket, server_side=True)
            peer.lock, peer.requests, peer.reply, peer.pages = Lock(), [], {}, None
            runner = Thread(target=peer.serve_forever)
            runner.start()
            try:
                exercise(args.driver, session, cert, peer)
            finally:
                peer.shutdown()
                runner.join()


if __name__ == "__main__":
    main()
