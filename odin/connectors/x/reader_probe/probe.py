#!/usr/bin/env python3
"""Exercise the external X reader API through an isolated loopback TLS peer."""

import argparse
from collections import deque
from collections.abc import Callable
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import re
import ssl
import subprocess
import tempfile
from threading import Lock, Thread


_OVERSIZED_LINE: bytes = b'{"data":{"id":"99","text":"' + b"x" * 1048576 + b'"}}\n'


def _write_oversized(write: Callable[[bytes], int]) -> None:
    for offset in range(0, len(_OVERSIZED_LINE), 1024):
        batch = _OVERSIZED_LINE[offset:offset + 1024]
        written = write(b"".join(b"1\r\n" + bytes((byte,)) + b"\r\n" for byte in batch))
        if written != 6 * len(batch):
            raise OSError("short oversized fixture write")


class Peer(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def do_GET(self):
        with self.server.lock:
            self.server.seen.append(
                (self.command, self.headers["Host"], self.path, self.headers["Authorization"])
            )
            status, payload = self.server.replies.popleft() if self.server.replies else (500, {})
        self.send_response(status)
        self.send_header("Connection", "close")
        self.close_connection = True
        if isinstance(payload, bytes):
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            try:
                if payload is _OVERSIZED_LINE:
                    _write_oversized(self.wfile.write)
                else:
                    for byte in payload:
                        self.wfile.write(b"1\r\n" + bytes((byte,)) + b"\r\n")
                self.wfile.write(b"0\r\n\r\n")
            except (BrokenPipeError, ConnectionResetError, ssl.SSLError):
                pass
        else:
            data = json.dumps(payload).encode()
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)


def exercise(driver, private, cert, peer):
    def invoke(*argv, stdin=None):
        action = argv[0] if argv[0] in {
            "setup", "graphql", "sdk-query", "stream", "saved", "closed", "cancel",
        } else "unknown"
        try:
            result = subprocess.run(
                [driver, str(private), str(cert), str(peer.server_port), *argv],
                input=stdin, text=True, capture_output=True, check=True, timeout=15,
            )
        except subprocess.CalledProcessError as error:
            # Forward only the fixed auth stage and numeric auth.Status.
            status = re.fullmatch(r"fixture auth (open|login) ([0-9]{1,3})", error.stderr.strip())
            detail = f" during auth {status[1]} (auth.Status {status[2]})" if status else ""
            raise AssertionError(f"reader fixture {action} exited {error.returncode}{detail}") from None
        except subprocess.TimeoutExpired:
            raise AssertionError(f"reader fixture {action} exceeded 15 seconds") from None
        return result.stdout.splitlines()

    def replies(*items):
        with peer.lock:
            assert not peer.replies
            peer.replies.extend(items)

    def wire():
        with peer.lock:
            assert not peer.replies
            seen = peer.seen[:]
            peer.seen.clear()
        for method, host, _, authorization in seen:
            assert (method, host, authorization) == ("GET", "api.x.com", "Bearer synthetic-reader")
        return [path for _, _, path, _ in seen]

    def cli(right):
        return ("--account", "xr", "--grant", right)

    invoke("setup")

    replies((200, {"data": {"id": "9", "username": "fixture", "hidden": "private"}}))
    result = invoke("graphql", "query", "{ who: accountMe { account: id } }", *cli("account_me"))
    assert result == ["0 Complete", '{"data":{"who":{"account":"9"}}}'], result
    assert wire() == ["/2/users/me?user.fields=id%2Cusername%2Cname"]

    invalid = invoke("graphql", "query", "{accountMe{id}}", *cli("posts"))
    assert invalid == ["2 Invalid"] and wire() == []

    for label, document, right, flags in (
        ("ungranted post order", '{posts(ids:["43","42"]){posts{id}}}', "posts", ()),
        ("ungranted search", '{searchPosts(query:"different"){posts{id}}}', "search_posts", ()),
        ("wrong credential kind", "{accountMe{id}}", "account_me", ("--credential", "oauth1")),
        ("read timeout above grant", "{accountMe{id}}", "account_me", ("--timeout-ms", "30001")),
    ):
        denied = invoke("graphql", "query", document, *cli(right), *flags)
        assert denied == ["2 Denied"], label
        assert wire() == [], label

    replies((200, {
        "data": [{"id": "42", "public_metrics": {"like_count": 0}}],
        "errors": [{"resource_id": "43", "type": "https://api.x.com/2/problems/resource-not-found"}],
    }))
    lookup = invoke("sdk-query", *cli("posts"), stdin=json.dumps({
        "version": "1", "operation": "posts", "arguments": {"ids": ["42", "43"]},
        "selection": ["posts.id", "posts.metrics.likeCount", "posts.metrics.replyCount",
                      "lookupAvailability.postId", "lookupAvailability.status"],
    }))
    assert lookup[0] == "1 Partial", lookup
    assert json.loads(lookup[1]) == {"data": {"posts": {
        "posts": [{"id": "42", "metrics": {"likeCount": 0, "replyCount": None}}],
        "lookupAvailability": [{"postId": "42", "status": "available"},
                               {"postId": "43", "status": "missing"}],
    }}}
    assert wire() == ["/2/tweets?ids=42,43&tweet.fields=id%2Cpublic_metrics"]

    replies((200, {"data": [{"id": "42", "text": "ok"}], "meta": {"next_token": "p/+=", "result_count": 1}}))
    search = invoke("graphql", "query",
                    '{ searchPosts(query:"a b", nextToken:"a+/=") { posts { id text } pageInfo { nextToken } } }',
                    *cli("search_posts"))
    assert search[0] == "0 Complete", search
    assert json.loads(search[1]) == {"data": {"searchPosts": {
        "posts": [{"id": "42", "text": "ok"}], "pageInfo": {"nextToken": "p/+="},
    }}}
    assert wire() == [
        "/2/tweets/search/recent?query=a%20b&max_results=10&next_token=a%2B%2F%3D&tweet.fields=id%2Ctext"
    ]

    replies((200, {"errors": [{"type": "https://api.x.com/2/problems/client-forbidden",
                              "detail": "private provider text"}]}))
    failure = invoke("sdk-query", *cli("search_posts"), stdin=json.dumps({
        "operation": "searchPosts", "arguments": {"query": "a b"}, "providerFailure": "output",
    }))
    assert failure[0] == "0 Complete", failure
    envelope = json.loads(failure[1])
    assert envelope["providerFailure"] == {"kind": "provider_error"}
    assert envelope["usage"]["requests"] == 1 and envelope["retry"]["retries"] == 0
    assert "private provider text" not in failure[1]
    assert len(wire()) == 1
    replies((200, {"data": "invalid shape"}))
    malformed = invoke("sdk-query", *cli("search_posts"), stdin=json.dumps({
        "operation": "searchPosts", "arguments": {"query": "a b"}, "providerFailure": "output",
    }))
    assert malformed == ["1 Partial"], malformed
    assert len(wire()) == 1

    replies(
        (200, {"data": {"id": "9"}}),
        (200, {"data": [{"id": "7"}, {"id": "8"}]}),
        (200, {"data": [
            {"id": "46", "created_at": "2026-01-03T00:00:00Z", "promoted_metrics": {"like_count": 0}},
            {"id": "42", "author_id": "8", "created_at": "2026-01-02T00:00:00Z"},
        ]}),
        (200, {"data": [{"id": "40", "created_at": "2026-01-01T00:00:00Z"}],
               "includes": {"users": [{"id": "8", "username": "merged", "hidden": "private"}]}}),
    )
    timeline = invoke("graphql", "query",
                      "{ home: followingTimeline(maxUsers:2,maxResults:2) { posts { id author { username } } "
                      "pageInfo { resultCount } } }", *cli("following_timeline"))
    assert timeline[0] == "0 Complete", timeline
    assert json.loads(timeline[1]) == {"data": {"home": {
        "posts": [{"id": "42", "author": {"username": "merged"}}], "pageInfo": {"resultCount": 2},
    }}}
    assert [path.split("?")[0] for path in wire()] == [
        "/2/users/me", "/2/users/9/following", "/2/users/7/tweets", "/2/users/8/tweets",
    ]

    fragment = b'{"data":{"id":"42","text":"'
    selected = '{"data":{"id":"43","text":"é","hidden":"private"}}'.encode()
    replies((200, fragment), (200, b"\r\n" + selected + b"\r\n"))
    sample = ("stream", "sample", *cli("stream.sample"), "--max-events", "1", "--duration", "8s")
    result = invoke(*sample)
    assert json.loads(result[0]) == {"id": "43", "text": "é"}, result
    assert result[1] == "0 1 Exhausted", result
    assert [path.split("?")[0] for path in wire()] == ["/2/tweets/sample/stream"] * 2

    replies((200, selected + b"\n"))
    assert invoke("closed", *sample) == ["1 0 Refused"]
    assert len(wire()) == 1

    replies((200, selected + b"\n" + selected + b"\n"))
    cancelled = invoke("cancel", "stream", "sample", *cli("stream.sample"),
                       "--max-events", "2", "--duration", "8s")
    assert len(cancelled) == 2 and cancelled[-1] == "1 1 Cancelled", cancelled
    assert len(wire()) == 1

    replies((200, _OVERSIZED_LINE))
    assert invoke(*sample) == ["1 0 Invalid"]
    assert len(wire()) == 1

    replies((200, b"\n"), (403, {"title": "not authorized"}))
    assert invoke(*sample) == ["1 0 Refused"]
    assert len(wire()) == 2

    saved = ("saved", "stream", "filtered", *cli("stream.filtered"), "--max-events", "1", "--duration", "8s")
    replies((200, selected + b"\n"))
    result = invoke(*saved)
    assert result[-1] == "0 1 Exhausted", result
    assert [path.split("?")[0] for path in wire()] == ["/2/tweets/search/stream"]
    assert invoke(*saved) == ["1 0 Refused"]
    assert wire() == []

    assert invoke("stream", "sample", *cli("stream.sample"),
                  "--max-events", "3", "--duration", "8s") == ["2 0 Refused"]
    assert wire() == []


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--driver", required=True, type=lambda path: str(Path(path).resolve()))
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="xreader.", dir=Path(".raven").resolve()) as directory:
        root = Path(directory)
        private = root / "profile"
        private.mkdir(mode=0o700)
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
            peer.lock, peer.seen, peer.replies = Lock(), [], deque()
            worker = Thread(target=peer.serve_forever)
            worker.start()
            try:
                exercise(args.driver, private, cert, peer)
            finally:
                peer.shutdown()
                worker.join()


if __name__ == "__main__":
    main()
