#!/usr/bin/env python3
"""Own a synthetic TLS relay for the native Odin event relay tests."""

import base64
from collections import Counter
import hashlib
import hmac
import json
import os
from pathlib import Path
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time

GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
SECRET = bytes(range(32))
LIMIT = 8 << 20
INVALID_FRAMES = {
    "masked": b"\x81\x80\x00\x00\x00\x00",
    "reserved": b"\xc1\x00",
    "continuation": b"\x80\x00",
    "invalid-utf8": b"\x81\x02\xc0\x80",
    "nonminimal": b"\x81\x7e\x00\x01x",
}


def make_tls(directory):
    ca = directory / "ca.pem"
    ca_key = directory / "ca.key"
    leaf = directory / "leaf.pem"
    key = directory / "leaf.key"
    csr = directory / "leaf.csr"
    extensions = directory / "extensions"
    extensions.write_text(
        "[leaf]\nbasicConstraints=critical,CA:FALSE\n"
        "subjectAltName=DNS:relay.test\nkeyUsage=critical,digitalSignature,keyEncipherment\n"
        "extendedKeyUsage=serverAuth\nauthorityKeyIdentifier=keyid,issuer\n"
    )
    ca_config = directory / "ca.cnf"
    ca_config.write_text(
        "[req]\ndistinguished_name=dn\nprompt=no\nx509_extensions=ca\n"
        "[dn]\nCN=Noko Event Relay Fixture\n"
        "[ca]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n"
        "subjectKeyIdentifier=hash\n"
    )
    commands = [
        ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
         "-keyout", ca_key, "-out", ca, "-config", ca_config],
        ["req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=relay.test",
         "-keyout", key, "-out", csr],
        ["x509", "-req", "-in", csr, "-CA", ca, "-CAkey", ca_key, "-set_serial", "2",
         "-days", "2", "-extfile", extensions, "-extensions", "leaf", "-out", leaf],
    ]
    env = dict(os.environ, OPENSSL_CONF=str(ca_config))
    for cmd in commands:
        result = subprocess.run(["/usr/bin/openssl", *cmd], env=env, capture_output=True, timeout=30)
        if result.returncode:
            raise RuntimeError(result.stderr.decode(errors="replace"))
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.set_alpn_protocols(["http/1.1"])
    context.load_cert_chain(leaf, key)
    return context, ca


def frame_header(opcode, size, final=True):
    first = opcode | (128 if final else 0)
    if size < 126:
        return bytes([first, size])
    if size < 65536:
        return bytes([first, 126]) + struct.pack("!H", size)
    return bytes([first, 127]) + struct.pack("!Q", size)


def frame(opcode, data, final=True):
    return frame_header(opcode, len(data), final) + data


def exact(conn, size):
    data = bytearray()
    while len(data) < size:
        piece = conn.recv(size - len(data))
        if not piece:
            raise EOFError("client closed")
        data += piece
    return bytes(data)


def read_control(conn, opcode, wanted):
    first, size = exact(conn, 2)
    assert first == 0x80 | opcode and size == 0x80 | len(wanted), "invalid client control"
    mask = exact(conn, 4)
    payload = exact(conn, len(wanted))
    assert bytes(value ^ mask[i % 4] for i, value in enumerate(payload)) == wanted


def expect_shutdown(conn):
    try:
        assert not conn.recv(1), "reader sent data after shutdown"
    except (ConnectionResetError, ssl.SSLEOFError):
        # A cancelled stream may leave unread frame bytes at the TCP peer.
        pass


def line(n, fetched=False):
    # Reverse canonical key order and retain the exact integer lexeme.
    return json.dumps(
        {"t": n, "fetched": fetched, "payload": {"n": n, "m": "あ", "large": 9007199254740993}},
        ensure_ascii=False, separators=(",", ":"),
    ).encode()


def signed_line(profile, stamp, request_host="127.0.0.1:8443", t=7, delivery="signed-one"):
    payload = {
        "instance": "fixture", "source": "relay", "scope": "fixture-scope", "kind": "hook",
        "t": t, "fetched": False, "payload": {"z": 9007199254740993, "a": [True, None]},
    }
    body = json.dumps(payload, separators=(",", ":")).encode()
    stamp_text = str(stamp).encode()
    signed = stamp_text + b"." + body
    header = b""
    if profile == "svix-v1":
        signed = delivery.encode() + b"." + signed
        header = b"Hook-Id: " + delivery.encode() + b"\r\n"
    tag = base64.b64encode(hmac.digest(SECRET, signed, "sha256"))
    raw = (
        b"POST /hooks/v1 HTTP/1.1\r\nHost: " + request_host.encode() + b"\r\n"
        b"Content-Type: application/json\r\nContent-Length: " + str(len(body)).encode() + b"\r\n"
        + header + b"Hook-Timestamp: " + stamp_text + b"\r\n"
        b"Hook-Signature: v1," + tag + b"\r\n\r\n" + body
    )
    return json.dumps({"t": t, "fetched": False, "payload": raw.decode()}, separators=(",", ":")).encode()


class Relay:
    def __init__(self, server, tls):
        self.server = server
        self.tls = tls
        self.attempts = Counter()
        self.stamps = {}
        self.keys = set()
        self.stop = threading.Event()
        self.errors = []

    def run(self):
        while not self.stop.is_set():
            try:
                conn, peer = self.server.accept()
            except TimeoutError:
                continue
            except OSError as exc:
                if not self.stop.is_set():
                    self.errors.append(exc)
                return
            try:
                assert peer[0] == "127.0.0.1"
                with conn:
                    conn.settimeout(20)
                    with self.tls.wrap_socket(conn, server_side=True) as stream:
                        self.exchange(stream)
            except Exception as exc:
                self.errors.append(exc)

    def exchange(self, conn):
        raw = b""
        while not raw.endswith(b"\r\n\r\n") and len(raw) < 16 * 1024:
            raw += exact(conn, 1)
        start, *fields, _, _ = raw.split(b"\r\n")
        method, path, protocol = start.split(b" ")
        assert method == b"GET" and protocol == b"HTTP/1.1" and path.startswith(b"/_ws/")
        assert b"fixture-api" not in path and b"?" not in path
        uuid = path[len(b"/_ws/"):].decode("ascii")
        headers = {}
        for field in fields:
            name, value = field.split(b":", 1)
            assert name.lower() not in headers
            headers[name.lower()] = value.strip()
        assert headers[b"host"] == b"relay.test"
        assert headers[b"authorization"] == b"Bearer fixture-api-key:fixture-api-secret"
        assert headers[b"upgrade"].lower() == b"websocket"
        assert headers[b"connection"].lower() == b"upgrade"
        assert headers[b"sec-websocket-version"] == b"13"
        nonce = headers[b"sec-websocket-key"]
        assert len(base64.b64decode(nonce, validate=True)) == 16 and nonce not in self.keys
        self.keys.add(nonce)
        self.attempts[uuid] += 1
        attempt = self.attempts[uuid]
        if uuid == "auth-denied":
            conn.sendall(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
            return
        accept = base64.b64encode(hashlib.sha1(nonce + GUID).digest())
        if uuid == "bad-accept":
            accept = b"invalid"
        response = (
            b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: WebSocket\r\n"
            b"Connection: keep-alive, Upgrade\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n"
        )
        if uuid == "stock" and attempt == 1:
            # Split the HTTP terminator, then coalesce buffered WebSocket data.
            for byte in response[:-1]:
                conn.sendall(bytes([byte]))
            conn.sendall(response[-1:] + frame(1, b'{"type":"ready"}'))
            first = line(0)
            split = first.index("あ".encode()) + 1
            for byte in frame(1, first[:split], False) + frame(9, b"ping"):
                conn.sendall(bytes([byte]))
            read_control(conn, 10, b"ping")
            for byte in frame(0, first[split:]):
                conn.sendall(bytes([byte]))
            conn.sendall(b"".join(frame(2, line(i)) for i in range(1, 60)))
            conn.sendall(frame(2, line(60))[:-1])
        elif uuid == "stock" and attempt == 2:
            conn.sendall(response + frame(1, line(59, True)))
            conn.sendall(b"".join(frame(1, line(i)) for i in range(60, 100)))
            reason = struct.pack("!H", 1008)
            conn.sendall(frame(8, reason))
            read_control(conn, 8, reason)
        elif uuid == "bounds":
            conn.sendall(response)
            for byte in frame_header(2, LIMIT):
                conn.sendall(bytes([byte]))
            conn.sendall(b"ready" + b" " * (LIMIT - 5))
            conn.sendall(frame_header(2, LIMIT + 1))  # No body should be read.
        elif uuid == "cancel":
            conn.sendall(response + frame(2, line(1)) + frame(2, line(2)))
            expect_shutdown(conn)
        elif uuid == "deadline" and attempt <= 2:
            conn.sendall(response + frame(2, line(1)))
            expect_shutdown(conn)
        elif uuid in ("svix-v1", "timestamp-body-v1") and attempt <= 2:
            if attempt == 1:
                self.stamps[uuid] = int(time.time())
            stamp = self.stamps[uuid]
            conn.sendall(response + frame(1, signed_line(uuid, stamp)))
            if attempt == 2:
                rejected = (signed_line(uuid, stamp, t=8) if uuid == "svix-v1" else
                            signed_line(uuid, stamp, "127.0.0.1:8444", t=8, delivery="signed-two"))
                conn.sendall(frame(1, rejected))
            expect_shutdown(conn)
        elif uuid in INVALID_FRAMES:
            conn.sendall(response + INVALID_FRAMES[uuid])
        elif uuid == "clean-close":
            reason = struct.pack("!H", 1000)
            conn.sendall(response + frame(8, reason))
            read_control(conn, 8, reason)
        elif uuid == "bad-accept":
            conn.sendall(response)
        else:
            raise AssertionError(f"unexpected subscription {uuid!r} attempt {attempt}")


def main(command):
    if not command:
        raise SystemExit("usage: loopback.py -- odin test ...")
    # TemporaryDirectory takes the caller's isolated TMPDIR. All child fixture
    # paths and the coordinator's native test binary remain under owned roots.
    with tempfile.TemporaryDirectory(prefix="noko-relay-") as raw_dir:
        directory = Path(raw_dir).resolve()
        ctx, ca = make_tls(directory)
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(4)
            listener.settimeout(0.2)
            port = listener.getsockname()[1]
            fixture = Relay(listener, ctx)
            worker = threading.Thread(target=fixture.run)
            worker.start()
            try:
                env = dict(
                    os.environ,
                    NOKO_RELAY_FIXTURE_ROOT=str(directory),
                    NOKO_RELAY_FIXTURE_PORT=str(port),
                    NOKO_RELAY_FIXTURE_CA=str(ca),
                )
                result = subprocess.run(command, env=env, timeout=180)
            finally:
                fixture.stop.set()
                worker.join()
            if fixture.errors:
                for error in fixture.errors:
                    print(f"relay fixture: {error!r}", file=sys.stderr)
                return 1
            if result.returncode:
                return result.returncode
            expected = Counter(stock=2, bounds=1, cancel=1, deadline=2, **{
                "auth-denied": 1, "bad-accept": 1, "svix-v1": 2, "timestamp-body-v1": 2,
                "clean-close": 1,
            })
            expected.update(INVALID_FRAMES.keys())
            if fixture.attempts != expected:
                print(f"relay fixture: unexpected connection counts {fixture.attempts}", file=sys.stderr)
                return 1
    return 0


if __name__ == "__main__":
    args = sys.argv[1:]
    sys.exit(main(args[1:] if args and args[0] == "--" else args))
