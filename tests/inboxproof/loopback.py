"""Own the exact-second Inboxproof regression's TLS peer and native process."""

import base64
from collections import Counter
import hashlib
import os
from pathlib import Path
import runpy
import socket
import subprocess
import sys
import tempfile
import threading


BASE = 2_000_000_000
ROOM = {"inboxproof-room-full": BASE + 600, "inboxproof-room-one-free": BASE + 300}


def run_connection(stream, support, nonces, connections):
    raw = bytearray()
    while not raw.endswith(b"\r\n\r\n"):
        if len(raw) >= 16 * 1024:
            raise ValueError("oversized upgrade request")
        raw += support["exact"](stream, 1)
    start, *fields, _, _ = bytes(raw).split(b"\r\n")
    method, path, protocol = start.split(b" ")
    route = path.removeprefix(b"/_ws/").decode("ascii")
    if method != b"GET" or protocol != b"HTTP/1.1" or path != b"/_ws/" + route.encode() or route not in ROOM:
        raise ValueError("unexpected upgrade request")
    headers = {}
    for field in fields:
        name, value = field.split(b":", 1)
        name = name.lower()
        if name in headers:
            raise ValueError("duplicate upgrade header")
        headers[name] = value.strip()
    for name, expected in (
        (b"host", b"relay.test"),
        (b"authorization", b"Bearer fixture-api-key:fixture-api-secret"),
        (b"upgrade", b"websocket"),
        (b"connection", b"upgrade"),
        (b"sec-websocket-version", b"13"),
    ):
        value = headers.get(name, b"")
        if name in (b"upgrade", b"connection"):
            value = value.lower()
        if value != expected:
            raise ValueError(f"unexpected upgrade header {name!r}")
    nonce = headers[b"sec-websocket-key"]
    if len(base64.b64decode(nonce, validate=True)) != 16 or nonce in nonces:
        raise ValueError("invalid or reused upgrade nonce")
    if connections[route]:
        raise ValueError("unexpected second connection")
    nonces.add(nonce)
    connections[route] += 1
    accept = base64.b64encode(hashlib.sha1(nonce + support["GUID"]).digest())
    response = (
        b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: WebSocket\r\n"
        b"Connection: keep-alive, Upgrade\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n"
    )
    line = support["signed_line"]("svix-v1", ROOM[route], delivery=route)
    stream.sendall(response + support["frame"](1, line))
    support["expect_shutdown"](stream)


def serve(listener, tls, support, stop, connections, errors):
    nonces = set()
    while not stop.is_set():
        try:
            connection, address = listener.accept()
        except TimeoutError:
            continue
        except OSError as error:
            errors.append(error)
            return
        try:
            with connection:
                if address[0] != "127.0.0.1":
                    raise ValueError("unexpected relay peer")
                connection.settimeout(8)
                with tls.wrap_socket(connection, server_side=True) as stream:
                    run_connection(stream, support, nonces, connections)
        except Exception as error:
            errors.append(error)
            return


def main(command):
    if not command:
        raise SystemExit("usage: loopback.py -- NATIVE_TEST_BINARY -tests:main.inboxproof_relay_exact_expiry")
    configured = os.environ.get("TMPDIR")
    if configured is None or not Path(configured).is_absolute() or not Path(configured).is_dir():
        raise SystemExit("TMPDIR must name the coordinator's private run directory")
    support = runpy.run_path(str(Path(__file__).resolve().parents[1] / "eventrelay" / "loopback.py"))
    with tempfile.TemporaryDirectory(prefix="inboxproof-relay-", dir=configured) as directory:
        root = Path(directory).resolve()
        tls, _ = support["make_tls"](root)
        (root / "original.json").write_bytes(support["signed_line"]("svix-v1", BASE + 300))
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
            listener.settimeout(0.2)
            connections = Counter()
            errors = []
            stop = threading.Event()
            worker = threading.Thread(target=serve, args=(listener, tls, support, stop, connections, errors))
            worker.start()
            try:
                env = dict(os.environ, NOKO_INBOXPROOF_FIXTURE_ROOT=str(root),
                           NOKO_INBOXPROOF_FIXTURE_PORT=str(listener.getsockname()[1]))
                result = subprocess.run(command, env=env, timeout=180)
            finally:
                stop.set()
                worker.join()
            for error in errors:
                print(f"inboxproof relay fixture: {error!r}", file=sys.stderr)
            if result.returncode:
                return result.returncode
            if errors or connections != Counter({name: 1 for name in ROOM}):
                print(f"inboxproof relay fixture: unexpected connection totals {connections}", file=sys.stderr)
                return 1
    return 0


if __name__ == "__main__":
    args = sys.argv[1:]
    sys.exit(main(args[1:] if args and args[0] == "--" else args))
