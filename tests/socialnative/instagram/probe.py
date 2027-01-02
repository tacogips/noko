#!/usr/bin/env python3
"""Run one isolated native Instagram journey against a loopback TLS peer."""
import argparse
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import os
import socket
import ssl
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread
from urllib.parse import parse_qs, urlsplit


class Peer(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def end_headers(self):
        self.send_header("Connection", "close")
        self.close_connection = True
        super().end_headers()

    def exchange(self):
        path = urlsplit(self.path)
        length = int(self.headers.get("Content-Length", 0))
        assert 0 <= length <= 65537, length
        drop_upload = bool(self.server.interrupted_prefix and
                           path.path == "/ig-api-upload/v26.0/456")
        observed_length = 3 if drop_upload else length
        body = self.rfile.read(observed_length)
        assert len(body) == observed_length
        self.server.calls.append((self.command, self.headers["Host"], path.path,
                                  parse_qs(path.query), body, self.headers["Authorization"],
                                  self.headers.get("offset"), self.headers.get("file_size")))
        if drop_upload:
            prefix = self.server.interrupted_prefix
            fd = os.open(prefix, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as output:
                assert output.write(body) == 3
                output.flush()
                os.fsync(output.fileno())
            parent = os.open(prefix.parent, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(parent)
            finally:
                os.close(parent)
            self.connection.shutdown(socket.SHUT_RDWR)
            self.close_connection = True
            return
        records = {
            "/v26.0/123/media": ({"id": "456", "uri": SESSION} if self.command == "POST"
                                else {"data": [{"id": "7"}]}),
            "/v26.0/15": {"messages": {"data": [{"id": "message"}],
                                      "paging": {"cursors": {"after": "later"},
                                                 "next": "https://untrusted.invalid"}}},
            "/v26.0/123": {"id": "123", "username": "fixture",
                          "business_discovery": {"id": "123", "username": "fixture"}},
            "/ig-api-upload/v26.0/456": {"success": True},
            "/ig-api-upload/v26.0/654": {"success": True},
            "/v26.0/123/media_publish": {"id": "789"},
            "/v26.0/123/subscribed_apps": {"success": True},
        }
        if path.path == "/v26.0/123/media_publish" and self.server.drop_publish:
            self.connection.shutdown(socket.SHUT_RDWR)
            self.close_connection = True
            return
        payload = json.dumps(records[path.path]).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    do_GET = exchange
    do_POST = exchange
    do_DELETE = exchange

    def log_message(self, *_args):
        pass


SESSION = "https://rupload.facebook.com/ig-api-upload/v26.0/456"


def exercise(driver, root, cert, server):
    def switch_journal(name, video=b"abcdefgh"):
        directory = root / name
        directory.mkdir(mode=0o700)
        for leaf, contents in {
            "create.json": b'{"media_type":"REELS","upload_type":"resumable"}',
            "video": video,
            "offset-video": b"abcdefgh",
            "publish.json": b'{"creation_id":"456"}',
        }.items():
            fd = os.open(directory / leaf, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as output:
                output.write(contents)
        return directory

    journal = switch_journal("journal")

    def invoke(op, *args, account="iw", login="instagram", fault="none"):
        process = subprocess.run(
            [driver, str(journal), str(cert), str(server.server_port), fault, op,
             "--account", account, "--grant", op, "--login", login,
             "--target-account", "123", *args],
            check=True, capture_output=True, text=True, timeout=20,
        )
        status, _, payload = process.stdout.partition("\n")
        return status, json.loads(payload) if payload else None

    def preview(op, operands, **options):
        code, value = invoke(op, *operands, "--plan", **options)
        assert code.startswith("0 "), (code, value)
        return value

    def apply_args(approval):
        return ["--apply", approval["intent"], "--confirm", approval["confirm"], "--yes"]

    for account, login, expected in (("fb", "facebook", "graph.facebook.com"),
                                     ("ir", "instagram", "graph.instagram.com")):
        code, value = invoke("account.get", account=account, login=login)
        assert code == "0 Complete" and value["data"]["username"] == "fixture", (code, value)
        assert server.calls[-1][:3] == ("GET", expected, "/v26.0/123")
        code, value = invoke("media.list", "--limit", "2", account=account, login=login)
        assert code == "0 Complete" and value["data"] == [{"id": "7"}], (code, value)
        assert server.calls[-1][:5] == ("GET", expected, "/v26.0/123/media", {
            "fields": ["id,caption,media_type,media_product_type,media_url,permalink,timestamp,username"],
            "limit": ["2"],
        }, b""), server.calls[-1]
    code, value = invoke("messaging.messages.list", "--conversation-id", "15", "--after", "cursor_=",
                         "--limit", "2", account="fb", login="facebook")
    assert code == "0 Complete" and value == {
        "data": [{"id": "message"}], "paging": {"cursors": {"after": "later"}},
    }, (code, value)
    assert server.calls[-1][3]["fields"][0].startswith("messages.limit(2).after(cursor_=){")
    before = len(server.calls)
    assert invoke("oembed.get", "--url", "https://www.instagram.com/p/fixture",
                  "--related-grant", "oembed.get@app", account="fb", login="facebook")[0].startswith("4 ")
    assert len(server.calls) == before
    code, value = invoke("accounts.business-discovery", "--username", "fixture", account="ir")
    assert code == "0 Complete" and value["data"]["id"] == "123", (code, value)

    create = ["--input", "create.json", "--read-grant", "create.json"]
    approved = preview("publish.create", create)
    code, value = invoke("publish.create", *create, *apply_args(approved))
    assert code == "0 Complete" and value["uri"] == SESSION and value["correlation"] == "456", (code, value)
    assert server.calls[-1][4] == b"media_type=REELS&upload_type=resumable"
    upload = ["--input", "video", "--read-grant", "video", "--creation-id", "456",
              "--uri", SESSION, "--offset", "0", "--predecessor", approved["intent"],
              "--upload-account", "up", "--reader-account", "iw", "--reader-grant", "publish.create"]
    approved_upload = preview("upload", upload)
    before = len(server.calls)
    swapped_container = [("457" if item == "456" else item) for item in upload]
    assert not invoke("upload", *swapped_container, *apply_args(approved_upload))[0].startswith("0 ")
    assert not invoke("upload", *upload, *apply_args(approved_upload), login="facebook")[0].startswith("0 ")
    for flag, replacement in (
        ("--uri", "https://rupload.facebook.com/ig-api-upload/v26.0/457"),
        ("--upload-account", "ir"), ("--reader-account", "ir"),
        ("--predecessor", "12" * 16), ("--offset", "8"), ("--offset", "9"),
    ):
        changed = upload[:]
        changed[changed.index(flag) + 1] = replacement
        assert not invoke("upload", *changed, *apply_args(approved_upload))[0].startswith("0 "), flag
    assert len(server.calls) == before
    (journal / "video").write_bytes(b"ABCDEFGH")
    assert not invoke("upload", *upload, *apply_args(approved_upload))[0].startswith("0 ")
    assert len(server.calls) == before
    replacement = journal / "replacement"
    replacement.write_bytes(b"abcdefgh")
    replacement.chmod(0o600)
    replacement.replace(journal / "video")
    assert not invoke("upload", *upload, *apply_args(approved_upload))[0].startswith("0 ")
    assert len(server.calls) == before
    approved_upload = preview("upload", upload)
    code, value = invoke("upload", *upload, *apply_args(approved_upload))
    assert code == "0 Complete" and value["acknowledged"] == 8, (code, value)
    assert server.calls[-1][0:3] == ("POST", "rupload.facebook.com", "/ig-api-upload/v26.0/456")
    assert server.calls[-1][4:] == (b"abcdefgh", "OAuth synthetic-upload", "0", "8")

    offset = ["--input", "offset-video", "--read-grant", "offset-video", "--creation-id", "654",
              "--uri", "https://rupload.facebook.com/ig-api-upload/v26.0/654", "--offset", "3",
              "--predecessor", "88" * 16, "--upload-account", "up", "--reader-account", "iw",
              "--reader-grant", "upload"]
    offset_approval = preview("upload", offset, fault="offset-proof")
    count = len(server.calls)
    assert not invoke("upload", *offset, *apply_args(offset_approval))[0].startswith("0 ")
    assert len(server.calls) == count
    code, value = invoke("upload", *offset, *apply_args(offset_approval), fault="offset-proof")
    assert code == "0 Complete" and value["acknowledged"] == 8, (code, value)
    assert server.calls[-1][4:] == (b"defgh", "OAuth synthetic-upload", "3", "8")

    publish = ["--input", "publish.json", "--read-grant", "publish.json", "--creation-id", "456",
               "--predecessor", approved_upload["intent"], "--reader-account", "iw",
               "--reader-grant", "upload"]
    approved_publish = preview("publish.publish", publish)
    before = len(server.calls)
    server.drop_publish = True
    code, _ = invoke("publish.publish", *publish, *apply_args(approved_publish))
    server.drop_publish = False
    assert code.endswith(" Unknown") and len(server.calls) == before + 1
    assert server.calls[-1][4] == b"creation_id=456"
    code, _ = invoke("publish.publish", "--status", approved_publish["intent"])
    assert code.endswith(" Unknown"), code
    code, _ = invoke("publish.publish", *publish, *apply_args(approved_publish))
    assert code.endswith(" Unknown") and len(server.calls) == before + 1

    subscription = ["--field", "comments", "--field", "story_insights"]
    approved_subscription = preview("subscriptions.subscribe", subscription)
    before = len(server.calls)
    code, _ = invoke("subscriptions.subscribe", *subscription, *apply_args(approved_subscription),
                     account="ir")
    assert not code.startswith("0 ") and len(server.calls) == before
    assert invoke("subscriptions.subscribe", *subscription,
                  *apply_args(approved_subscription)[:-1])[0] == "2 Invalid"
    assert len(server.calls) == before
    code, value = invoke("subscriptions.subscribe", *subscription, *apply_args(approved_subscription))
    assert code == "0 Complete" and value["durable"], (code, value)
    assert server.calls[-1][2:5] == ("/v26.0/123/subscribed_apps", {}, b"subscribed_fields=comments%2Cstory_insights")
    assert len(server.calls) == before + 1
    delete = preview("subscriptions.delete", [])
    assert len(server.calls) == before + 1
    result = invoke("subscriptions.delete", *apply_args(delete))
    assert result[0] == "0 Complete" and result[1]["durable"], result
    assert server.calls[-1][:5] == ("DELETE", "graph.instagram.com", "/v26.0/123/subscribed_apps", {}, b"")
    assert invoke("subscriptions.delete", *apply_args(delete)) == result
    assert len(server.calls) == before + 2

    for length in (65536, 65537):
        video = b"x" * (length - 1) + b"y"
        journal = switch_journal(f"complete-{length}", video)
        created = preview("publish.create", create)
        assert invoke("publish.create", *create, *apply_args(created))[0] == "0 Complete"
        fresh_upload = upload[:]
        fresh_upload[fresh_upload.index("--predecessor") + 1] = created["intent"]
        uploaded = preview("upload", fresh_upload)
        code, result = invoke("upload", *fresh_upload, *apply_args(uploaded))
        assert code == "0 Complete" and result["acknowledged"] == length, (length, code, result)
        assert server.calls[-1][4:] == (video, "OAuth synthetic-upload", "0", str(length))
        fresh_publish = publish[:]
        fresh_publish[fresh_publish.index("--predecessor") + 1] = uploaded["intent"]
        published = preview("publish.publish", fresh_publish)
        before = len(server.calls)
        code, result = invoke("publish.publish", *fresh_publish, *apply_args(published))
        assert code == "0 Complete" and result["durable"] and result["correlation"] == "789"
        assert server.calls[-1][:5] == ("POST", "graph.instagram.com", "/v26.0/123/media_publish",
                                        {}, b"creation_id=456")
        assert invoke("publish.publish", "--status", published["intent"])[0] == "0 Complete"
        assert len(server.calls) == before + 1

    journal = switch_journal("interrupted-upload")
    created = preview("publish.create", create)
    assert invoke("publish.create", *create, *apply_args(created))[0] == "0 Complete"
    first_upload = upload[:]
    first_upload[first_upload.index("--predecessor") + 1] = created["intent"]
    interrupted = preview("upload", first_upload)
    before = len(server.calls)
    observed = root / "peer-prefix"
    server.interrupted_prefix = observed
    try:
        code, _ = invoke("upload", *first_upload, *apply_args(interrupted))
        assert code.endswith(" Unknown"), code
    finally:
        server.interrupted_prefix = None
    assert observed.read_bytes() == b"abc"
    assert server.calls[-1][4:] == (b"abc", "OAuth synthetic-upload", "0", "8")
    assert len(server.calls) == before + 1
    for _ in range(2):
        assert invoke("upload", "--status", interrupted["intent"])[0].endswith(" Unknown")
    tail = first_upload[:]
    for flag, value in (("--offset", "3"), ("--predecessor", interrupted["intent"]),
                        ("--reader-grant", "upload")):
        tail[tail.index(flag) + 1] = value
    assert not invoke("upload", *tail, "--plan")[0].startswith("0 ")
    unconfirmed_publish = publish[:]
    unconfirmed_publish[unconfirmed_publish.index("--predecessor") + 1] = interrupted["intent"]
    assert not invoke("publish.publish", *unconfirmed_publish, "--plan")[0].startswith("0 ")
    assert invoke("upload", *first_upload, *apply_args(interrupted))[0].endswith(" Unknown")
    assert len(server.calls) == before + 1 and observed.read_bytes() == b"abc"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("driver", type=Path)
    parser.add_argument("--work-root", type=Path)
    args = parser.parse_args()
    with TemporaryDirectory(prefix="noko-instagram-", dir=args.work_root) as directory:
        root = Path(directory).resolve()
        ca, key = root / "peer.pem", root / "peer.key"
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
             "-subj", "/CN=instagram-fixture",
             "-addext", "subjectAltName=DNS:graph.facebook.com,DNS:graph.instagram.com,DNS:rupload.facebook.com",
             "-keyout", str(key), "-out", str(ca)], check=True, capture_output=True, timeout=20,
        )
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(ca, key)
        with HTTPServer(("127.0.0.1", 0), Peer) as server:
            server.socket = tls.wrap_socket(server.socket, server_side=True)
            server.calls = []
            server.drop_publish = False
            server.interrupted_prefix = None
            owner = Thread(target=server.serve_forever)
            owner.start()
            try:
                exercise(args.driver.resolve(), root, ca, server)
            finally:
                server.shutdown()
                owner.join()


if __name__ == "__main__":
    main()
