"""Serve a finite X wire transcript to one foreground native regression."""
import json
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
from http.server import BaseHTTPRequestHandler, HTTPServer
from threading import Thread
from urllib.parse import quote


def compact(value):
    return json.dumps(value, separators=(",", ":")).encode()


ACTOR = ("GET", "/2/users/me?user.fields=id", b"", {"data": {"id": "9"}})


def relationship(path, field, enabled, coordinate):
    return ("POST" if enabled else "DELETE", path if enabled else path + "/42",
            compact({coordinate: "42"}) if enabled else b"", {"data": {field: enabled}}, "writer")


ACTOR_ROWS = [
    ("retweets", "retweeted", True, "tweet_id"),
    ("retweets", "retweeted", False, "tweet_id"),
    ("bookmarks", "bookmarked", True, "tweet_id"),
    ("bookmarks", "bookmarked", False, "tweet_id"),
    ("likes", "liked", True, "tweet_id"),
    ("likes", "liked", False, "tweet_id"),
    ("following", "following", True, "target_user_id"),
    ("following", "following", False, "target_user_id"),
    ("muting", "muting", True, "target_user_id"),
    ("muting", "muting", False, "target_user_id"),
    ("followed_lists", "following", True, "list_id"),
    ("followed_lists", "following", False, "list_id"),
    ("pinned_lists", "pinned", True, "list_id"),
    ("pinned_lists", "pinned", False, "list_id"),
]
POST = ("POST", "/2/tweets", b'{"text":"Hi"}', {"data": {"id": "81", "text": "Hi"}}, "writer")
RULES = "/2/tweets/search/stream/rules?dry_run=true"
ADD = b'{"add":[{"value":"synthetic"}]}'
LOOKUP = "/2/tweets?ids=42,43" + "".join(
    "&" + key + "=" + quote(value, safe="")
    for key, value in [
        ("tweet.fields", "id,text,author_id,created_at,lang,public_metrics,entities,attachments,referenced_tweets"),
        ("expansions", "author_id,attachments.media_keys,referenced_tweets.id,referenced_tweets.id.author_id"),
        ("user.fields", "id,name,username,created_at,description,location,url,verified,profile_image_url,public_metrics"),
        ("media.fields", "media_key,type,url,preview_image_url,alt_text,width,height,duration_ms"),
    ]
)
ITEM = {"id": "42", "text": "unselected"}


COLLECTION_OWNER = "/2/users/me?user.fields=id%2Cname%2Cusername"
SDK_OWNER = "/2/users/me?user.fields=id%2Cusername%2Cname"
COLLECTION_SUFFIX = LOOKUP[len("/2/tweets?ids=42,43"):]
COLLECTION_LOOKUP = "/2/tweets?ids=42" + COLLECTION_SUFFIX
COLLECTION_AUTHOR = ("/2/tweets/search/recent?query=from%3Aa&max_results=25"
                     "&start_time=2026-01-02T00%3A00%3A00Z&end_time=2026-01-03T00%3A00%3A00Z"
                     + COLLECTION_SUFFIX)
OWNER = {"data": {"id": "9", "username": "Owner"}}
COLLECTION_ROW = {"id": "42", "text": "Hi", "created_at": "2026-01-02T12:00:00Z"}
AUTHOR_PAGE = {"data": [COLLECTION_ROW | {"author_id": "7"}],
               "meta": {"result_count": 1},
               "includes": {"users": [{"id": "7", "username": "a"}]}}


def collection_get(target, reply):
    return ("GET", target, b"", reply, "reader")


def collection_owner_subject():
    # Ordered to match collection_owner_subject_tls. Every entrance receives
    # identical response bytes, including the extra SDK exchange on refusals.
    for reply, sdk_refusal, page in (
        (OWNER, False, True),
        ({"data": {"id": "8", "username": "Owner"}}, True, False),
        ({"data": {"id": "9", "username": "other"}}, False, False),
        (b'{"data":', True, False),
        (b'{"data":{"id":"8","id":"9","username":"Owner"}}', True, False),
        ({"data": {"username": "Owner"}}, True, False),
        ({"data": {"id": 8, "username": "Owner"}}, True, False),
        ({"data": {"id": "8"}}, True, False),
        ({"data": {"id": "8", "username": ""}}, True, False),
        ({"data": {"id": "8", "username": 8}}, True, False),
        ({"data": {"id": "12345678901234567890", "username": "Owner"}}, True, False),
        ({"data": {"id": "8x", "username": "Owner"}}, True, False),
        ({"data": {"id": "8", "username": "Ow.ner"}}, True, False),
        ({"data": {"id": "8", "username": "Owner"}, "errors": [{"title": "partial"}]}, True, False),
        ({"errors": [{"title": "private-provider-detail"}]}, False, False),
        (OWNER, True, False),  # Publish refusal
        (302, True, False),
        (None, True, False),
    ):
        yield collection_get(SDK_OWNER, reply)
        if sdk_refusal:
            yield collection_get(SDK_OWNER, reply)
        yield collection_get(COLLECTION_OWNER, reply)
        yield collection_get(COLLECTION_OWNER, reply)
        if page:
            yield collection_get(COLLECTION_LOOKUP, {"data": [COLLECTION_ROW]})
        yield collection_get(COLLECTION_OWNER, reply)
        if page:
            yield collection_get(COLLECTION_AUTHOR, AUTHOR_PAGE)

    yield collection_get(COLLECTION_OWNER, OWNER)  # owner copy receives no storage
    yield collection_get(SDK_OWNER, OWNER)  # public Reader copy receives an allocation error
    yield collection_get(SDK_OWNER, OWNER)  # revoke at ordinary Publish
    for _ in range(2):
        yield collection_get(COLLECTION_OWNER, OWNER)  # revoke at owner Publish
        yield collection_get(COLLECTION_OWNER, OWNER)  # stop the collection turn


def summary(**counters):
    return {"meta": {"summary": counters}}


CASES = {
    "repost": [
        request
        for suffix, field, flag, coord in ACTOR_ROWS
        for request in [(*ACTOR, "reader"), (*ACTOR, "reader"),
                        relationship("/2/users/9/" + suffix, field, flag, coord)]
    ],
    "durability": [POST, (*POST[:3], None, POST[4]), POST, POST, POST],
    "validation": [
        ("POST", RULES + "&delete_all=true", ADD,
         summary(created=1, not_created=2, deleted=3, not_deleted=4, invalid=5, valid=6), "writer"),
        ("POST", RULES + "&delete_all=false", ADD, summary(created=0, valid=0), "writer"),
        ("POST", RULES, ADD, summary(), "writer"),
        ("POST", RULES, ADD, summary(created=-1), "writer"),
        ("POST", RULES, ADD, None, "writer"),
        ("POST", RULES, ADD, 302, "writer"),
        ("POST", "/2/tweets/search/stream/rules?dry_run=false", ADD, summary(created=1), "writer"),
        ("POST", "/2/tweets/search/stream/rules", ADD, summary(created=1), "writer"),
    ],
    "collection-owner": [
        collection_get(COLLECTION_OWNER, OWNER),
        collection_get(COLLECTION_LOOKUP, {"data": [COLLECTION_ROW]}),
        collection_get(COLLECTION_OWNER, OWNER),
        collection_get(COLLECTION_AUTHOR, AUTHOR_PAGE),
        collection_get(COLLECTION_OWNER, {"data": {"id": "9", "username": "other"}}),
        collection_get(COLLECTION_OWNER, b'{"data":'),
        collection_get(COLLECTION_OWNER, {"errors": [{"title": "partial"}]}),
        collection_get(COLLECTION_OWNER, {"data": {"id": "8", "username": "Owner"}}),
        collection_get(COLLECTION_OWNER, OWNER),
        collection_get(COLLECTION_OWNER, OWNER | {"includes": {"users": [{"id": "7", "username": "a"}]}}),
    ],
    "collection-owner-subject": list(collection_owner_subject()),
    "posts": [
        ("GET", LOOKUP, b"", {"data": [ITEM, {"id": "43", "text": "hidden"}],
                             "meta": {"result_count": 2}}, "reader"),
        ("GET", LOOKUP, b"", {"data": [ITEM],
                             "errors": [{"resource_id": "43", "title": "Not Found"}],
                             "meta": {"result_count": 1}}, "reader"),
        ("GET", LOOKUP, b"", {"data": [ITEM, ITEM], "meta": {"result_count": 2}}, "reader"),
        ("GET", LOOKUP, b"", {"data": [ITEM, {"id": "44"}], "meta": {"result_count": 2}}, "reader"),
    ],
}


class Peer(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def exchange(self):
        self.connection.settimeout(5)
        self.close_connection = True
        length = int(self.headers.get("Content-Length", "0"))
        if not 0 <= length <= 4096:
            self.server.errors.append("unexpected body length")
            self.send_error(400)
            return
        actual = (self.command, self.path, self.rfile.read(length))
        index = len(self.server.seen)
        self.server.seen.append(actual)
        if index >= len(self.server.expected):
            self.server.errors.append(f"extra request {index}: {actual!r}")
            self.send_error(400)
            return
        verb, target, body, reply, role = self.server.expected[index]
        if (actual != (verb, target, body) or self.headers.get("Host") != "api.x.com" or
                self.headers.get("Authorization") != f"Bearer synthetic-execution-{role}"):
            self.server.errors.append(f"unexpected request {index}: {actual!r}")
            self.send_error(400)
            return
        if reply is None:
            self.connection.shutdown(socket.SHUT_RDWR)
            return
        if isinstance(reply, int):
            code, payload = reply, b""
        else:
            code, payload = 200, reply if isinstance(reply, bytes) else compact(reply)
        self.send_response(code)
        if code == 302:
            self.send_header("Location", "https://api.x.com/no-redirect")
        self.send_header("Content-Type", "application/json")
        self.send_header("Connection", "close")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    do_GET = do_POST = do_DELETE = exchange


def main(case, command):
    if not command:
        raise SystemExit("supply the foreground command for the selected native Odin regression")
    with tempfile.TemporaryDirectory(prefix="x-execution-") as temp:
        cert, key = Path(temp) / "fixture.pem", Path(temp) / "fixture.key"
        subprocess.run(
            ["openssl", "req", "-x509", "-nodes", "-newkey", "rsa:2048", "-subj", "/CN=api.x.com",
             "-addext", "subjectAltName=DNS:api.x.com", "-days", "1", "-keyout", str(key), "-out", str(cert)],
            check=True, capture_output=True, timeout=15,
        )
        with HTTPServer(("127.0.0.1", 0), Peer) as peer:
            peer.expected, peer.seen, peer.errors = CASES[case], [], []
            tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            tls.load_cert_chain(cert, key)
            peer.socket = tls.wrap_socket(peer.socket, server_side=True)
            server = Thread(target=peer.serve_forever)
            server.start()
            try:
                result = subprocess.run(command, timeout=120, env={
                    **os.environ, "NOKO_X_EXECUTION_TLS_PORT": str(peer.server_port),
                    "NOKO_X_EXECUTION_TLS_CA": str(cert),
                })
            finally:
                peer.shutdown()
                server.join()
            if peer.errors or len(peer.seen) != len(peer.expected):
                print(f"{case}: saw {len(peer.seen)} of {len(peer.expected)} requests", file=sys.stderr)
                for error in peer.errors:
                    print(error, file=sys.stderr)
                raise SystemExit(result.returncode or 1)
            raise SystemExit(result.returncode)


if __name__ == "__main__":
    if len(sys.argv) < 3 or sys.argv[1] not in CASES:
        raise SystemExit("usage: execution_tls_fixture.py {" + ",".join(CASES) + "} test-command...")
    main(sys.argv[1], sys.argv[2:])
