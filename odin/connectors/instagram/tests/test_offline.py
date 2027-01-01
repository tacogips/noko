"""Offline controls for the Instagram peer and its dedicated CLI."""

from http.client import HTTPConnection, RemoteDisconnected
from io import BytesIO
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import offline


GRAPH = "graph.instagram.com"
FACEBOOK = "graph.facebook.com"
UPLOAD = "rupload.facebook.com"
AUDIT = b"0 8 8 abc settled\n3 8 5 de settled\n5 8 3 fgh complete\n"


class PeerControls(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.keep = self.root / "borrowed"
        self.keep.touch()
        self.addCleanup(lambda: self.assertEqual(list(self.root.iterdir()), [self.keep]))

    def exchange(self, peer, host, method, path, token, body=None, *, disconnect=False, **headers):
        connection = HTTPConnection("127.0.0.1", peer.port, timeout=5)
        trust = ssl.create_default_context(cafile=str(peer.pem))
        with socket.create_connection(("127.0.0.1", peer.port), timeout=5) as raw:
            with trust.wrap_socket(raw, server_hostname=host) as tls:
                connection.sock = tls
                connection.request(method, path, body=body, headers={
                    "Host": host, "Authorization": token, **headers,
                })
                if disconnect:
                    with self.assertRaises(RemoteDisconnected):
                        connection.getresponse()
                else:
                    with connection.getresponse() as reply:
                        self.assertEqual(reply.status, 200)
                        self.assertTrue(reply.read())

    def reads(self, peer):
        self.exchange(peer, GRAPH, "GET", "/v26.0/123/media?limit=2", "Bearer fixture-reader")
        self.exchange(peer, FACEBOOK, "GET", "/v26.0/123/media", "Bearer fixture-facebook")
        self.exchange(peer, FACEBOOK, "GET", "/v26.0/123", "Bearer fixture-facebook")
        self.exchange(peer, FACEBOOK, "GET", "/v26.0/15?fields=messages.limit(2).after(cursor_=)%7B",
                      "Bearer fixture-facebook")
        self.exchange(peer, FACEBOOK, "GET",
                      "/v26.0/instagram_oembed?url=https%3A%2F%2Fwww.instagram.com%2Fp%2Ffixture&maxwidth=640",
                      "Bearer fixture-app")

    def features(self, peer, *, delete=True):
        self.exchange(peer, GRAPH, "POST", "/v26.0/123/messages", "Bearer fixture-messaging",
                      b'{"recipient":{"id":"456"},"message":{"text":"hello"},"tag":"HUMAN_AGENT"}')
        self.exchange(peer, GRAPH, "POST", "/v26.0/123/subscribed_apps", "Bearer fixture-writer",
                      b"subscribed_fields=comments%2Cstory_insights")
        if delete:
            self.exchange(peer, GRAPH, "DELETE", "/v26.0/123/subscribed_apps", "Bearer fixture-writer")

    def continuation(self, peer):
        self.exchange(peer, GRAPH, "POST", "/v26.0/123/media", "Bearer fixture-writer",
                      b"media_type=REELS&upload_type=resumable")
        for offset in (0, 3, 5):
            self.exchange(peer, UPLOAD, "POST", "/ig-api-upload/v26.0/456", "OAuth fixture-upload",
                          b"abcdefgh"[offset:], disconnect=offset != 5, offset=str(offset), file_size="8")
        self.exchange(peer, GRAPH, "POST", "/v26.0/123/media_publish", "Bearer fixture-writer",
                      b"creation_id=456")

    def ranges(self, peer):
        for container, length in (("457", 65536), ("458", 65537)):
            self.exchange(peer, GRAPH, "POST", "/v26.0/123/media", f"Bearer writer-{container}",
                          b"media_type=REELS&upload_type=resumable")
            self.exchange(peer, UPLOAD, "POST", f"/ig-api-upload/v26.0/{container}", f"OAuth upload-{container}",
                          bytes(i % 251 for i in range(length)), offset="0", file_size=str(length))
            if container == "457":
                self.exchange(peer, GRAPH, "POST", "/v26.0/123/media_publish", "Bearer writer-457",
                              b"creation_id=457", disconnect=True)

    def test_two_fresh_contexts_accept_different_operation_orders(self):
        operations = (self.reads, self.features, self.continuation, self.ranges)
        roots = set()
        for order in (operations, operations[::-1]):
            with offline._instagram_peer(self.root) as peer:
                self.assertNotIn(peer.root, roots)
                roots.add(peer.root)
                self.assertEqual(peer.root.parent, self.root)
                self.assertTrue(peer.pem.is_file())
                self.assertFalse(peer.audit.exists())
                self.assertEqual(offline._instagram_env(peer), {
                    "NOKO_INSTAGRAM_TEST_PEM": str(peer.pem),
                    "NOKO_INSTAGRAM_TEST_PORT": str(peer.port),
                    "NOKO_INSTAGRAM_TEST_AUDIT": str(peer.audit),
                })
                for operation in order:
                    operation(peer)
                self.assertEqual(peer.audit.read_bytes(), AUDIT)
            self.assertFalse(peer.root.exists())
            with self.assertRaises(ConnectionRefusedError):
                socket.create_connection(("127.0.0.1", peer.port), timeout=1).close()

    def test_missing_or_extra_request_refuses_even_with_complete_audit(self):
        for extra in (False, True):
            with self.subTest(extra=extra), self.assertRaisesRegex(AssertionError, "unexpected Instagram requests"):
                with offline._instagram_peer(self.root) as peer:
                    self.continuation(peer)
                    self.ranges(peer)
                    self.reads(peer)
                    self.features(peer, delete=extra)
                    if extra:
                        self.exchange(peer, GRAPH, "GET", "/v26.0/123/media?limit=2", "Bearer fixture-reader")

    def test_wrong_first_offset_refuses_without_recording_progress(self):
        with self.assertRaisesRegex(AssertionError, r"\[AssertionError\(\)\]"):
            with offline._instagram_peer(self.root) as peer:
                self.exchange(peer, UPLOAD, "POST", "/ig-api-upload/v26.0/456", "OAuth fixture-upload",
                              b"defgh", disconnect=True, offset="3", file_size="8")
                self.assertFalse(peer.audit.exists())

    def test_truncated_audit_refuses_with_all_requests_present(self):
        with self.assertRaisesRegex(AssertionError, "unexpected Instagram audit"):
            with offline._instagram_peer(self.root) as peer:
                self.reads(peer)
                self.features(peer)
                self.continuation(peer)
                self.ranges(peer)
                peer.audit.write_bytes(AUDIT[:-1])

    def test_stale_audit_refuses_before_yield(self):
        def leave_stale_audit(argv, **kwargs):
            root = Path(argv[argv.index("-out") + 1]).parent
            (root / "audit").write_bytes(AUDIT)

        with patch.object(offline.subprocess, "run", side_effect=leave_stale_audit):
            with self.assertRaisesRegex(AssertionError, "audit already exists"):
                with offline._instagram_peer(self.root):
                    self.fail("yielded a peer with a stale audit")

    def test_openssl_setup_failure_refuses_before_yield(self):
        error = subprocess.CalledProcessError(19, ["openssl"])
        with patch.object(offline.subprocess, "run", side_effect=error) as run:
            with self.assertRaises(subprocess.CalledProcessError) as failure:
                with offline._instagram_peer(self.root):
                    self.fail("yielded a peer after setup failed")
        self.assertIs(failure.exception, error)
        self.assertEqual(run.call_args.kwargs["timeout"], 30)

    def test_child_and_close_failures_are_both_retained(self):
        child = subprocess.CalledProcessError(17, ["odin"])
        close = offline.Fixture.server_close

        def close_then_raise(server):
            close(server)
            raise OSError("close failed")

        with patch.object(offline.Fixture, "server_close", close_then_raise):
            with self.assertRaisesRegex(OSError, "close failed") as failure:
                with offline._instagram_peer(self.root):
                    raise child
        self.assertIs(failure.exception.__context__, child)

    def test_worker_exception_refuses(self):
        failed = threading.Event()

        def fail_worker():
            failed.set()
            raise RuntimeError("worker failed")

        with patch.object(offline.Fixture, "service_actions", side_effect=fail_worker):
            with self.assertRaisesRegex(AssertionError, "worker failed"):
                with offline._instagram_peer(self.root):
                    self.assertTrue(failed.wait(timeout=5))

    def test_stalled_tls_handshake_and_http_read_refuse(self):
        for handshake in (False, True):
            with self.subTest(handshake=handshake), patch.object(offline, "_SOCKET_TIMEOUT", 0.5):
                with self.assertRaisesRegex(AssertionError, "TimeoutError"):
                    with offline._instagram_peer(self.root) as peer:
                        with socket.create_connection(("127.0.0.1", peer.port), timeout=5) as raw:
                            if handshake:
                                self.assertEqual(raw.recv(1), b"")
                            else:
                                trust = ssl.create_default_context(cafile=str(peer.pem))
                                with trust.wrap_socket(raw, server_hostname=GRAPH) as connection:
                                    self.assertEqual(connection.recv(1), b"")

    def test_dedicated_child_failure_and_stream_checks(self):
        run = subprocess.run
        sentinel = b"fixture-signature-secret"
        for stdout, stderr in ((b"output", b"diagnostic"), (sentinel, b""), (b"", sentinel)):
            with self.subTest(stdout=stdout, stderr=stderr):
                captured_out, captured_err = BytesIO(), BytesIO()

                def invoke(argv, **kwargs):
                    if argv[0] == "openssl":
                        return run(argv, **kwargs)
                    env = kwargs["env"]
                    root = Path(env["HOME"])
                    self.assertEqual(root.parent, self.root)
                    self.assertTrue(all(env[key] == str(root) for key in ("TMPDIR", "TMP", "TEMP")))
                    self.assertEqual(kwargs["timeout"], 180)
                    self.assertEqual(argv, [
                        Path(sys.executable).resolve(), "test", "odin/cmd/noko", "-debug", "-o:none",
                        "-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access",
                        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                        "-define:NOKO_INSTAGRAM_TLS_TEST=true",
                        "-define:ODIN_TEST_NAMES=" + ",".join(offline.OFFLINE_TESTS),
                        "-out:" + str(root / "instagram-tests"),
                    ])
                    return subprocess.CompletedProcess(argv, 17, stdout, stderr)

                with (
                    patch.object(offline.subprocess, "run", side_effect=invoke),
                    patch.object(sys, "argv", ["offline.py", str(self.root), sys.executable]),
                    patch.object(sys, "stdout", SimpleNamespace(buffer=captured_out)),
                    patch.object(sys, "stderr", SimpleNamespace(buffer=captured_err)),
                ):
                    if sentinel in (stdout, stderr):
                        with self.assertRaisesRegex(AssertionError, "exposed a synthetic credential"):
                            offline.main()
                        self.assertEqual((captured_out.getvalue(), captured_err.getvalue()), (b"", b""))
                    else:
                        with self.assertRaises(subprocess.CalledProcessError) as failure:
                            offline.main()
                        self.assertEqual(failure.exception.returncode, 17)
                        self.assertEqual((captured_out.getvalue(), captured_err.getvalue()), (stdout, stderr))

    def test_all_disclosure_sentinels_are_refused_in_either_stream(self):
        for sentinel in (
            b"fixture-reader", b"fixture-facebook", b"fixture-app", b"fixture-messaging", b"fixture-writer",
            b"fixture-upload", b"fixture-challenge-secret", b"fixture-signature-secret",
        ):
            for streams in ((sentinel, b""), (b"", sentinel)):
                with self.subTest(streams=streams), self.assertRaisesRegex(AssertionError, "synthetic credential"):
                    offline._check_instagram_output(*streams)


if __name__ == "__main__":
    unittest.main()
