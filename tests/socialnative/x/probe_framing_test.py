"""Check X peer framing and, with a driver, the native APPEND receipts."""
import argparse
from io import BytesIO
import json
import stat
from pathlib import Path
import socket
import ssl
from tempfile import TemporaryDirectory
from threading import Lock, Thread
from types import SimpleNamespace
import unittest
from unittest.mock import Mock

from journeys import Journey, approval, attached, attached_oauth1, multipart, outcome
from probe import Peer, Reply, TLS_Server, driver_call, isolated_run, private_race_report
from writer_vectors import compact


class MalformedAppendPeer(Peer):
    def send_response(self, code, message=None):
        super().send_response(code, message)
        if code == 204:
            self.send_header("Content-Length", "0")


class FramingTest(unittest.TestCase):
    def exchange(self, reply, handler=Peer):
        wire = BytesIO()
        connection = Mock(spec=socket.socket)
        connection.makefile.return_value = BytesIO(
            b"POST /2/media/upload/123/append HTTP/1.1\r\nHost: api.x.com\r\n"
            b"Authorization: Bearer synthetic-x\r\nContent-Length: 4\r\n\r\ndata"
        )
        connection.sendall.side_effect = wire.write
        server = SimpleNamespace(lock=Lock(), requests=[], content_types=[], script=[reply], reply=None)
        handler(connection, ("127.0.0.1", 0), server)
        self.assertEqual(server.script, [])
        self.assertEqual(server.requests, [
            ("POST", "api.x.com", "/2/media/upload/123/append", b"data", "Bearer synthetic-x")
        ])
        return wire.getvalue(), connection

    def check_204(self, response, framing):
        head, payload = response.split(b"\r\n\r\n", 1)
        status, *headers = head.lower().split(b"\r\n")
        self.assertEqual(status, b"http/1.1 204 no content")
        self.assertIn(b"connection: close", headers)
        framing_headers = [line for line in headers
                           if line.startswith((b"content-length:", b"transfer-encoding:"))]
        self.assertEqual(framing_headers, framing)
        self.assertEqual(payload, b"")

    def test_204_has_no_framing_headers_or_payload(self):
        for empty in (None, b""):
            with self.subTest(body=empty):
                response, connection = self.exchange(Reply(204, empty))
                self.check_204(response, [])
                connection.shutdown.assert_not_called()

    def test_204_rejects_payload(self):
        for body in (b"data", {}, [], "", False, 0):
            with self.subTest(body=body), self.assertRaisesRegex(ValueError, "requires an empty body"):
                Reply(204, body)

    def test_malformed_204_injects_only_content_length_zero(self):
        response, _ = self.exchange(Reply(204, None), MalformedAppendPeer)
        self.check_204(response, [b"content-length: 0"])

    def test_none_disconnects_before_response(self):
        response, connection = self.exchange(None)
        self.assertEqual(response, b"")
        connection.shutdown.assert_called_once_with(socket.SHUT_RDWR)

    def test_json_and_chunked_framing(self):
        response, _ = self.exchange(Reply(200, {"id": "123"}))
        head, payload = response.split(b"\r\n\r\n", 1)
        self.assertIn(b"Content-Length: 13", head.split(b"\r\n"))
        self.assertEqual(payload, b'{"id": "123"}')
        response, _ = self.exchange(b"ab")
        head, payload = response.split(b"\r\n\r\n", 1)
        self.assertIn(b"Transfer-Encoding: chunked", head.split(b"\r\n"))
        self.assertEqual(payload, b"1\r\na\r\n1\r\nb\r\n0\r\n\r\n")


CHUNK = 4 * 1024 * 1024
TOTAL = CHUNK + 97
INIT = {"data": {"id": "123"}}


def attachment(j):
    data = (bytes(range(251)) * (TOTAL // 251 + 1))[:TOTAL]
    path = j.session / "fixture.png"
    path.touch(mode=0o600, exist_ok=False)
    path.write_bytes(data)
    j.provision("xr", "reader", [(78, "media.status")], ("", "123"))
    j.provision("xw", "writer", [(18, "create_post"), (54, "finalize_media_upload"),
                                (72, "upload_media"), (73, "append_media_upload"),
                                (77, "media.initialize")], ("", "123"), ("", str(j.session)))
    args = ("create_post", "--account", "xw", "--grant", "create_post", "--select", "id",
            "--arguments", compact({"text": "hello", "attachments": [
                {"kind": "image", "filePath": str(path)}]}), "--read-grant", str(path),
            "--related-grant", "upload_media@xw", "--related-grant", "media.initialize@xw",
            "--related-grant", "append_media_upload@xw", "--related-grant", "finalize_media_upload@xw",
            "--reader-account", "xr", "--reader-grant", "media.status")
    return args, data


def check_requests(j, data, segments):
    init, *appends = j.take()
    assert init[:2] == ("POST", "/2/media/upload/initialize")
    assert json.loads(init[2]) == {"media_type": "image/png", "total_bytes": TOTAL,
                                  "media_category": "tweet_image"}
    assert len(appends) == segments
    for index, request in enumerate(appends):
        multipart(request, "/2/media/upload/123/append", [("segment_index", str(index))],
                  data[index * CHUNK:(index + 1) * CHUNK], "media")


def check_append_receipts(j):
    args, data = attachment(j)
    for segments, acknowledged in ((1, CHUNK), (2, TOTAL)):
        phase = 1 + segments
        action = (*args, "--correlation", f"append-receipt-{segments}")
        pair = approval(j.invoke(*action, "--plan"))
        j.empty()
        j.script(INIT, *(Reply(204, None) for _ in range(segments)))
        outcome(j.invoke(*action, *pair, cut=f"After_Receipt@{phase}"),
                1, "Unknown", phases=phase - 1, durable=False)
        check_requests(j, data, segments)
        status = (*args[:5], "--status", pair[1])
        receipt, = outcome(j.invoke(*status), 1, "Partial", phases=phase, durable=False)
        assert receipt == {"category": "Partial", "phase": phase + 1, "confirmed": phase,
                           "acknowledged": acknowledged, "durable": False}
        j.empty()


def check_malformed_append(j):
    args, data = attachment(j)
    pair = approval(j.invoke(*args, "--plan"))
    j.empty()
    j.script(INIT, Reply(204, None))
    expected = {"category": "Unknown", "phase": 2, "confirmed": 1,
                "acknowledged": 0, "durable": True}
    status = (*args[:5], "--status", pair[1])
    applied, = outcome(j.invoke(*args, *pair), 1, "Unknown", phases=1, durable=True)
    assert applied == expected
    check_requests(j, data, 1)
    for invocation in (status, (*args, *pair)):
        reopened, = outcome(j.invoke(*invocation), 1, "Unknown", phases=1, durable=True)
        assert reopened == expected
        j.empty()


def verify_report_creation(root):
    report = root / "mode-check.jsonl"
    with private_race_report(report) as stream:
        assert stat.S_IMODE(report.stat().st_mode) == 0o600
        stream.write("{}\n")
    alias = root / "mode-link"
    alias.symlink_to(report)
    for path in (report, alias):
        try:
            with private_race_report(path):
                raise AssertionError("race report must not replace an existing file")
        except FileExistsError:
            pass
    assert report.read_bytes() == b"{}\n"


def native(driver, openssl, root):
    verify_report_creation(root)
    cert, key = root / "ca.pem", root / "key.pem"
    generated = isolated_run(
        openssl, ("req", "-x509", "-nodes", "-newkey", "rsa:2048", "-subj", "/CN=api.x.com",
                  "-addext", "subjectAltName=DNS:api.x.com,DNS:api.twitter.com,DNS:upload.twitter.com",
                  "-days", "1", "-keyout", key, "-out", cert), root, None,
    )
    assert generated.returncode == 0, "fixture TLS certificate generation failed"
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(cert, key)
    for handler, cases in (
        (MalformedAppendPeer, (("malformed-append", check_malformed_append),)),
        (Peer, (("append-receipts", check_append_receipts),
                ("attached", lambda j: attached(j, Reply)),
                ("attached-oauth1", lambda j: attached_oauth1(j, Reply, set())))),
    ):
        with TLS_Server(tls) as peer:
            peer.RequestHandlerClass = handler
            peer.lock, peer.requests, peer.reply, peer.pages = Lock(), [], {}, None
            peer.script, peer.unexpected, peer.content_types = None, 0, []
            worker = Thread(target=peer.serve_forever)
            worker.start()
            try:
                for name, check in cases:
                    check(Journey(driver, root / name, cert, peer, driver_call))
                    print(f"X {name} assertions complete")
            finally:
                peer.shutdown()
                worker.join()


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("X native framing controls require enabled assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("driver", "openssl", "work-root"):
        parser.add_argument(f"--{name}", required=True, type=lambda path: Path(path).resolve(strict=True))
    cli = parser.parse_args()
    with TemporaryDirectory(prefix="noko-x-framing-", dir=cli.work_root) as temp:
        native(cli.driver, cli.openssl, Path(temp).resolve())
