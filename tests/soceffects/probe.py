#!/usr/bin/env python3
"""Exercise the production social effect seam with a private loopback TLS peer."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
from threading import Event, Lock, Thread


@dataclass(frozen=True)
class Request:
    method: str
    host: str
    path: str
    body: bytes
    range: str | None = None
    content_type: str | None = None


MUTATIONS = (
    Request("POST", "api.x.com", "/2/tweets", b'{"text":"synthetic"}'),
    Request("POST", "www.googleapis.com", "/upload/youtube/v3/videos?uploadType=resumable",
            b'{"status":{"privacyStatus":"private"}}'),
    Request("POST", "graph.threads.com", "/v1.0/123/threads_publish", b'{"creation_id":"456"}'),
    Request("POST", "graph.instagram.com", "/v26.0/123/media_publish", b'{"creation_id":"456"}'),
    Request("POST", "business-api.tiktok.com", "/open_api/v1.3/campaign/status/update/",
            b'{"advertiser_id":"123","campaign_ids":["456"],"operation_status":"DISABLE"}'),
    Request("POST", "googleads.googleapis.com", "/v25/customers/123/googleAds:mutate",
            b'{"partialFailure":false,"validateOnly":false}'),
    Request("DELETE", "analyticsadmin.googleapis.com", "/v1alpha/properties/123", b""),
    Request("POST", "graph.facebook.com", "/v25.0/act_123/campaigns", b'{"status":"PAUSED"}'),
)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def end_headers(self):
        self.send_header("Connection", "close")
        self.close_connection = True
        super().end_headers()

    def do_POST(self):
        self.exchange()

    def do_PUT(self):
        self.exchange()

    def do_DELETE(self):
        self.exchange()

    def do_GET(self):
        self.exchange()

    def exchange(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        request = Request(self.command, self.headers.get("Host"), self.path, body,
                          self.headers.get("Content-Range"), self.headers.get("Content-Type"))
        with self.server.lock:
            self.server.requests.append((request, self.headers.get("Authorization")))
            reply = self.server.reply
            block = self.server.block
        if block is not None:
            started, release = block
            started.set()
            if not release.wait(10):
                self.close_connection = True
                return
        if self.path == "/stream":
            self.send_response(200)
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            try:
                for byte in self.server.frames:
                    self.wfile.write(b"1\r\n" + bytes([byte]) + b"\r\n")
                    self.wfile.flush()
                self.wfile.write(b"0\r\n\r\n")
            except (BrokenPipeError, ConnectionResetError, ssl.SSLError):
                pass
            return
        if self.path == "/verify":
            reply = b'{"id":"456","verdict":"no-effect"}'
        elif self.path == "/items":
            reply = b'{"next":"again"}'
        elif self.path == "/items?cursor=again":
            reply = b'{"next":"again"}' if self.server.repeat_cursor else b'{"next":""}'
        if reply is None:
            self.close_connection = True
            self.connection.shutdown(socket.SHUT_RDWR)
            return
        status = 200
        if self.command == "PUT" and self.headers.get("Content-Range") == "bytes 0-8388607/8388612":
            status, reply = 308, b""
        elif self.command == "PUT":
            reply = b'{"id":"456","changed":true,"private":true}'
        self.send_response(status)
        if status == 308:
            self.send_header("Range", "bytes=0-8388607" if not self.server.bad_range else "bytes=0-8388606")
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)

    def log_message(self, *_args):
        pass


def states(output):
    code, category, phase, confirmed, durable = output.split()
    return int(code), category, int(phase), int(confirmed), durable == "true"


def exercise(driver, root, ca, server):
    def invoke(mode, private, ordinal, fault="none", approval=("-", "-"),
               previous="-", width="single"):
        return subprocess.run(
            [driver, mode, str(private), str(ca), str(server.server_port), str(ordinal),
             fault, *approval, previous, width],
            check=True, text=True, capture_output=True, timeout=15,
        ).stdout.strip()

    def approve(private, ordinal, **options):
        record = json.loads(invoke("issue", private, ordinal, **options))
        assert record["issued"] == 1000 and record["expires"] == 1300, record
        assert len(record["intent"]) == 32 and len(record["confirm"]) == 64, record
        return record["intent"], record["confirm"]

    def journal(name):
        folder = root / name
        folder.mkdir(mode=0o700)
        return folder

    def observe():
        with server.lock:
            requests = server.requests[:]
            server.requests.clear()
        assert all(token == "Bearer synthetic-token" for _, token in requests), requests
        return [request for request, _ in requests]

    for ordinal, expected in enumerate(MUTATIONS, 1):
        store = journal(f"family-{ordinal}")
        approval = approve(store, ordinal)
        assert observe() == []
        result = states(invoke("apply", store, ordinal, approval=approval))
        assert result == (0, "Complete", 1, 1, True), (ordinal, result)
        assert observe() == [expected]
        assert states(invoke("status", store, ordinal, approval=approval)) == result
        assert states(invoke("apply", store, ordinal, approval=approval)) == result
        another = approve(store, ordinal)
        assert states(invoke("apply", store, ordinal, approval=another))[1] == "Unknown"
        assert observe() == []

    store = journal("lost-ack")
    approval = approve(store, 3)
    server.reply = None
    assert states(invoke("apply", store, 3, approval=approval))[1] == "Unknown"
    assert observe() == [MUTATIONS[2]]
    server.reply = b'{"id":"456","changed":true}'
    assert states(invoke("status", store, 3, approval=approval))[1] == "Unknown"
    assert states(invoke("apply", store, 3, approval=approval))[1] == "Unknown"
    assert observe() == []
    assert states(invoke("reconcile", store, 3, approval=approval))[1] == "Unsent"
    assert observe() == [Request("GET", MUTATIONS[2].host, "/verify", b"")]
    assert states(invoke("apply", store, 3, approval=approval))[1] == "Unsent"
    another = approve(store, 3, previous=approval[0])
    assert states(invoke("apply", store, 3, approval=another, previous=approval[0]))[1] == "Complete"
    assert observe() == [MUTATIONS[2]]

    for fault, expected in (("after-consume", "Unknown"), ("wire-cut", "Unknown"),
                            ("revoke", "Unsent"), ("receipt", "Unknown"),
                            ("expired", "Unsent"), ("rollback", "Unsent"),
                            ("wrong-role", "Denied"), ("changed", "Denied")):
        store = journal(fault)
        approval = approve(store, 5)
        assert states(invoke("apply", store, 5, fault, approval))[1] == expected, fault
        assert observe() == ([MUTATIONS[4]] if fault == "receipt" else []), fault
        if fault == "receipt":
            assert states(invoke("status", store, 5, approval=approval)) == (0, "Complete", 1, 1, True)

    store = journal("missing-meta-broker")
    approval = approve(store, 8)
    assert states(invoke("apply", store, 8, "no-broker", approval))[1] == "Unknown"
    assert observe() == []

    store = journal("prefix")
    approval = approve(store, 6, width="multi")
    assert states(invoke("apply", store, 6, "second-cut", approval, width="multi"))[1:4] == ("Unknown", 2, 1)
    assert states(invoke("status", store, 6, approval=approval))[1:4] == ("Unknown", 2, 1)
    assert states(invoke("apply", store, 6, approval=approval, width="multi"))[1:4] == ("Unknown", 2, 1)
    assert observe() == [MUTATIONS[5]]

    store = journal("duplicate-key")
    approval = approve(store, 1)
    server.reply = b'{"id":"456","changed":true,"\\u0069d":"456"}'
    assert states(invoke("apply", store, 1, approval=approval))[1] == "Unknown"
    assert observe() == [MUTATIONS[0]]
    server.reply = b'{"id":"456","changed":true}'

    store = journal("race")
    approvals = [approve(store, 4) for _ in range(2)]
    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(lambda approval: states(invoke("apply", store, 4, approval=approval)), approvals))
    assert sorted(result[1] for result in results) == ["Complete", "Unknown"], results
    assert observe() == [MUTATIONS[3]]

    store = journal("active-reconcile")
    approval = approve(store, 3)
    started, release = Event(), Event()
    server.block = (started, release)
    with ThreadPoolExecutor(max_workers=1) as pool:
        future = pool.submit(invoke, "apply", store, 3, approval=approval)
        try:
            assert started.wait(5)
            assert states(invoke("reconcile", store, 3, approval=approval))[1] == "Unknown"
            assert observe() == [MUTATIONS[2]]
        finally:
            release.set()
        assert states(future.result())[1] == "Complete"
    server.block = None

    store = journal("short-output")
    approval = approve(store, 7)
    assert states(invoke("apply", store, 7, "output", approval)) == (1, "Complete", 1, 1, True)
    assert observe() == [MUTATIONS[6]]
    assert states(invoke("status", store, 7, approval=approval)) == (0, "Complete", 1, 1, True)
    receipt = store / f"social-v1-{approval[0]}-500000001"
    with receipt.open("r+b") as record:
        record.seek(-1, 2)
        last = record.read(1)
        record.seek(-1, 2)
        record.write(bytes([last[0] ^ 1]))
    assert states(invoke("status", store, 7, approval=approval))[1] == "Unknown"
    assert states(invoke("apply", store, 7, approval=approval))[1] == "Unknown"
    assert observe() == []

    store = journal("x-multipart")
    media = store / "media"
    media.write_bytes(b"data")
    media.chmod(0o600)
    approval = approve(store, 1, width="upload")
    result = states(invoke("apply", store, 1, approval=approval, width="upload"))
    assert result == (0, "Complete", 1, 1, True), result
    assert observe() == [Request(
        "POST", MUTATIONS[0].host, "/2/media/upload",
        b'--synthetic\r\nContent-Disposition: form-data; name="media"\r\n\r\ndata\r\n--synthetic--\r\n',
        content_type="multipart/form-data; boundary=synthetic",
    )]

    store = journal("changed-input")
    media = store / "media"
    media.write_bytes(b"data")
    media.chmod(0o600)
    approval = approve(store, 1, width="upload")
    media.write_bytes(b"edit")
    assert states(invoke("apply", store, 1, approval=approval, width="upload"))[1] == "Denied"
    assert observe() == []
    media.unlink()
    media.symlink_to(root / "x-multipart" / "media")
    assert states(invoke("apply", store, 1, approval=approval, width="upload"))[1] == "Denied"
    assert observe() == []

    large = b"x" * (8 * 1024 * 1024)
    for bad in (False, True):
        store = journal(f"youtube-range-{bad}")
        media = store / "media"
        media.write_bytes(large + b"tail")
        media.chmod(0o600)
        server.bad_range = bad
        approval = approve(store, 2, width="upload")
        result = states(invoke("apply", store, 2, approval=approval, width="upload"))
        target = "/upload/youtube/v3/videos?upload_id=synthetic"
        expected = [Request("PUT", MUTATIONS[1].host, target, large, "bytes 0-8388607/8388612")]
        if bad:
            assert result[1] == "Unknown", result
        else:
            assert result == (0, "Complete", 2, 2, True), result
            expected.append(Request("PUT", MUTATIONS[1].host, target, b"tail", "bytes 8388608-8388611/8388612"))
        assert observe() == expected
        assert states(invoke("apply", store, 2, approval=approval, width="upload")) == result
        assert observe() == []

    store = journal("read-pages")
    assert invoke("read", store, 2) == "Complete 2 2"
    requests = [Request("GET", MUTATIONS[1].host, path, b"")
                for path in ("/items", "/items?cursor=again")]
    assert observe() == requests
    server.repeat_cursor = True
    assert invoke("read", store, 2) == "Partial 1 1"
    assert observe() == requests

    store = journal("stream")
    cases = (
        ('\r\n{"text":"é"}\r\n{"text":"two"}\n'.encode(), "Exhausted 2 2"),
        (b'{"text":"\xff"}\n', "Invalid 0 0"),
        (b'{"text":', "Dropped 0 0"),
        (b'"two"}\n', "Refused 0 0"),
        (b"x" * 66 + b"\n", "Invalid 0 0"),
    )
    for frames, expected in cases:
        server.frames = frames
        assert invoke("stream", store, 1) == expected
        assert observe() == [Request("GET", MUTATIONS[0].host, "/stream", b"")]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("driver", type=Path)
    parser.add_argument("--work-root", type=Path, required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="soceffects-", dir=args.work_root) as directory:
        root = Path(directory)
        ca, key = root / "peer.pem", root / "peer.key"
        names = ",".join("DNS:" + item.host for item in MUTATIONS)
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
             "-subj", "/CN=isolated-social-peer", "-addext", f"subjectAltName={names}",
             "-keyout", str(key), "-out", str(ca)], check=True, capture_output=True, timeout=20,
        )
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(ca, key)
        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            server.socket = tls.wrap_socket(server.socket, server_side=True)
            server.requests = []
            server.reply = b'{"id":"456","changed":true}'
            server.repeat_cursor = False
            server.bad_range = False
            server.block = None
            server.frames = b""
            server.lock = Lock()
            worker = Thread(target=server.serve_forever)
            worker.start()
            try:
                exercise(args.driver.resolve(), root, ca, server)
            finally:
                server.shutdown()
                worker.join()
    print("native social shared transport and journal probes passed")


if __name__ == "__main__":
    main()
