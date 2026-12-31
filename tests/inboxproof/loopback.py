"""Own the Inboxproof TLS peer and native process."""

import base64
from collections import Counter
import hashlib
import hmac
import json
import os
from pathlib import Path
import runpy
import re
import socket
import subprocess
import sys
import tempfile
import threading


BASE = 2_000_000_000
ROOM = {"inboxproof-room-full": BASE + 600, "inboxproof-room-one-free": BASE + 300}


def run_connection(stream, support, nonces, connections, replay=None):
    raw = bytearray()
    while not raw.endswith(b"\r\n\r\n"):
        if len(raw) >= 16 * 1024:
            raise ValueError("oversized upgrade request")
        raw += support["exact"](stream, 1)
    start, *fields, _, _ = bytes(raw).split(b"\r\n")
    method, path, protocol = start.split(b" ")
    route = path.removeprefix(b"/_ws/").decode("ascii")
    allowed = route in ROOM if replay is None else re.fullmatch(r"replay-[a-zA-Z0-9]{6}", route)
    if method != b"GET" or protocol != b"HTTP/1.1" or path != b"/_ws/" + route.encode() or not allowed:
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
    if replay is None and connections[route]:
        raise ValueError("unexpected second connection")
    nonces.add(nonce)
    connections[route] += 1
    accept = base64.b64encode(hashlib.sha1(nonce + support["GUID"]).digest())
    response = (
        b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: WebSocket\r\n"
        b"Connection: keep-alive, Upgrade\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n"
    )
    if replay is None:
        line = support["signed_line"]("svix-v1", ROOM[route], delivery=route)
        stream.sendall(response + support["frame"](1, line))
        support["expect_shutdown"](stream)
    else:
        stream.sendall(response)
        control, root, stop = replay
        owner = root / route
        instance = (owner / "instance").read_text(encoding="ascii")
        if not re.fullmatch(r"[0-9a-f]{64}", instance):
            raise ValueError("invalid replay instance")
        messages = replay_messages(support, instance)
        for name, wire in messages.items():
            target = owner / (name + ".json")
            if target.exists():
                if target.read_bytes() != wire:
                    raise ValueError("replay fixture frame changed across connection")
            else:
                with target.open("xb") as product:
                    product.write(wire)
        replay_connection(stream, support, route, control, messages, stop)


def replay_messages(support, instance):
    def signed(profile, stamp, delivery="signed-one"):
        record = json.loads(support["signed_line"](profile, stamp, delivery=delivery))
        head, body = record["payload"].split("\r\n\r\n")
        body = body.replace('"instance":"fixture"', f'"instance":"{instance}"')
        return resign(record, head, stamp, delivery, body)

    def resign(record, head, stamp, delivery, body):
        signature = hmac.digest(support["SECRET"], f"{delivery}.{stamp}.{body}".encode(), "sha256")
        header = re.sub(r"Hook-Signature: v1,[^\r\n]*",
                        "Hook-Signature: v1," + base64.b64encode(signature).decode(), head)
        header = re.sub(r"Content-Length: [0-9]+", f"Content-Length: {len(body.encode())}", header)
        return json.dumps(dict(record, payload=header + "\r\n\r\n" + body)).encode()

    original = signed("svix-v1", BASE + 300)
    record = json.loads(original)
    head, body = record["payload"].split("\r\n\r\n")
    incomplete = json.dumps(dict(record, payload=record["payload"][:-1])).encode()
    changed_body = body.replace('"z":9007199254740993', '"z":9007199254740994')

    return {
        "Original": original,
        "Early": signed("svix-v1", BASE - 300),
        "TooEarly": signed("svix-v1", BASE - 301),
        "TooLate": signed("svix-v1", BASE + 301),
        "IncompleteFrame": incomplete,
        "Room": signed("svix-v1", BASE + 600, delivery="inboxproof-room-replay"),
        "SignedConflict": resign(record, head, BASE + 300, "signed-one", body + " "),
        "BodyConflict": resign(record, head, BASE + 300, "signed-one", changed_body),
    }


def replay_connection(stream, support, route, control, messages, stop):
    frame = support["frame"](1, messages["Original"])
    fragments = {"Header": frame[:1], "Length": frame[:3], "Payload": frame[:-1]}
    while not stop.is_set():
        try:
            peer, address = control.accept()
        except TimeoutError:
            continue
        with peer:
            if address[0] != "127.0.0.1":
                raise ValueError("unexpected control peer")
            peer.settimeout(8)
            with peer.makefile("rb") as request:
                action = request.readline(128).decode("ascii")
            prefix = route + " "
            if not action.startswith(prefix) or not action.endswith("\n"):
                raise ValueError("unexpected replay connection identity")
            action = action[len(prefix):-1]
            if action == "Finish":
                support["expect_shutdown"](stream)
            elif action == "Lost":
                stream.shutdown(socket.SHUT_RDWR)
            elif action in fragments:
                stream.sendall(fragments[action])
            else:
                stream.sendall(support["frame"](1, messages[action]))
            peer.sendall(b"K")
            if action in ("Finish", "Lost"):
                return


def serve(listener, tls, support, stop, connections, errors, replay=None):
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
                    run_connection(stream, support, nonces, connections, replay)
        except Exception as error:
            errors.append(error)
            return


def main(command, replay_mode=False):
    if not command:
        raise SystemExit("usage: loopback.py [--replay] -- NATIVE_TEST_BINARY -tests:TEST")
    configured = os.environ.get("TMPDIR")
    if configured is None or not Path(configured).is_absolute() or not Path(configured).is_dir():
        raise SystemExit("TMPDIR must name the coordinator's private run directory")
    support = runpy.run_path(str(Path(__file__).resolve().parents[1] / "eventrelay" / "loopback.py"))
    with tempfile.TemporaryDirectory(prefix="inboxproof-relay-", dir=configured) as directory:
        root = Path(directory).resolve()
        tls, _ = support["make_tls"](root)
        (root / "original.json").write_bytes(support["signed_line"]("svix-v1", BASE + 300))
        with socket.socket() as listener, socket.socket() as control:
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
            listener.settimeout(0.2)
            connections = Counter()
            errors = []
            stop = threading.Event()
            replay = None
            env = dict(os.environ, NOKO_INBOXPROOF_FIXTURE_ROOT=str(root),
                       NOKO_INBOXPROOF_FIXTURE_PORT=str(listener.getsockname()[1]))
            env.pop("NOKO_INBOXPROOF_RELAY_CONTROL_PORT", None)
            if replay_mode:
                for name in ("catalog-config", "catalog-store"):
                    (root / name).mkdir(mode=0o700)
                for name in ("NOKO_CATALOG_PROJECT", "NOKO_CATALOG_PROJECT_FD",
                             "NOKO_CATALOG_CONFIG_FD", "NOKO_CATALOG_STORE_FD"):
                    env.pop(name, None)
                env.update(NOKO_CATALOG_CONFIG=str(root / "catalog-config"),
                           NOKO_CATALOG_STORE=str(root / "catalog-store"))
                control.bind(("127.0.0.1", 0))
                control.listen(1)
                control.settimeout(0.2)
                env["NOKO_INBOXPROOF_RELAY_CONTROL_PORT"] = str(control.getsockname()[1])
                replay = control, root, stop
            worker = threading.Thread(target=serve, args=(listener, tls, support, stop, connections, errors, replay))
            worker.start()
            try:
                result = subprocess.run(command, env=env, timeout=180)
            finally:
                stop.set()
                worker.join()
            for error in errors:
                print(f"inboxproof relay fixture: {error!r}", file=sys.stderr)
            if result.returncode:
                return result.returncode
            expected_connections = bool(connections) if replay_mode else connections == Counter({name: 1 for name in ROOM})
            if errors or not expected_connections:
                print(f"inboxproof relay fixture: unexpected connection totals {connections}", file=sys.stderr)
                return 1
    return 0


if __name__ == "__main__":
    args = sys.argv[1:]
    replay_mode = bool(args and args[0] == "--replay")
    if replay_mode:
        args = args[1:]
    sys.exit(main(args[1:] if args and args[0] == "--" else args, replay_mode))
