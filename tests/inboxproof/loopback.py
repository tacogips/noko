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
        control, root, stop = replay
        owner = root / route
        instance = (owner / "instance").read_text(encoding="ascii")
        if not re.fullmatch(r"[0-9a-f]{64}", instance):
            raise ValueError("invalid replay instance")
        profile = (owner / "profile").read_text(encoding="ascii")
        if profile not in {"svix-v1", "timestamp-body-v1"}:
            raise ValueError("unexpected signed profile")
        messages, golden = replay_messages(support, instance, profile)
        for name, wire in golden.items():
            target = owner / (name + ".golden")
            if target.exists():
                if target.read_bytes() != wire:
                    raise ValueError("replay fixture identity changed across connection")
            else:
                with target.open("xb") as product:
                    product.write(wire)
        size = str(len(support["frame"](1, messages["Original"]))).encode()
        target = owner / "frame-size"
        if target.exists():
            if target.read_bytes() != size:
                raise ValueError("replay fixture frame length changed across connection")
        else:
            with target.open("xb") as product:
                product.write(size)
        record_peer_count(owner, 0)
        stream.sendall(response)
        replay_connection(stream, support, route, control, owner, messages, stop)


def record_peer_count(owner, column):
    path = owner / "peer-counts"
    counts = [int(value) for value in path.read_text(encoding="ascii").split()]
    if len(counts) != 3 or min(counts) < 0:
        raise ValueError("invalid peer counters")
    counts[column] += 1
    update = owner / "peer-counts.next"
    with update.open("x", encoding="ascii") as out:
        out.write(" ".join(str(value) for value in counts) + "\n")
    update.replace(path)


def replay_messages(support, instance, profile):
    def compact(value, **options):
        return json.dumps(value, separators=(",", ":"), **options)

    def signed(stamp, delivery="signed-one", *, integer=9007199254740993,
               extra="", host="127.0.0.1:8443"):
        record = json.loads(support["signed_line"](profile, stamp, request_host=host, delivery=delivery))
        head, body = record["payload"].split("\r\n\r\n")
        body = body.replace('"instance":"fixture"', f'"instance":"{instance}"')
        body = body.replace("9007199254740993", str(integer)) + extra
        stamp_body = f"{stamp}.{body}".encode()
        signed_input = delivery.encode() + b"." + stamp_body if profile == "svix-v1" else stamp_body
        signature = hmac.digest(support["SECRET"], signed_input, "sha256")
        header = re.sub(r"Hook-Signature: v1,[^\r\n]*",
                        "Hook-Signature: v1," + base64.b64encode(signature).decode(), head)
        header = re.sub(r"Content-Length: [0-9]+", f"Content-Length: {len(body.encode())}", header)
        record["payload"] = header + "\r\n\r\n" + body

        # Build the golden values independently of the native verifier and
        # keep the adjacent integers in their exact decimal representation.
        payload = {"a": [True, None], "z": integer}
        canonical = compact(payload, sort_keys=True)
        event_id = "relay:" + hashlib.sha256(f"{canonical}.7".encode()).hexdigest()
        envelope = compact({"event_id": event_id, "occurred_at": 7, "payload": payload, "source_id": "relay"})
        key = delivery if profile == "svix-v1" else hashlib.sha256(stamp_body).hexdigest()
        fields = [str(stamp).encode(), body.encode()]
        signed_digest = hashlib.sha256(b"".join(len(field).to_bytes(8, "big") + field for field in fields)).hexdigest()
        canonical_digest = hashlib.sha256(f"7.{canonical}".encode()).hexdigest()
        reference = "\n".join([key, signed_digest, canonical_digest, event_id, envelope, str(stamp)])
        return record, reference.encode()

    messages, golden = {}, {}
    for name, stamp, delivery, changes in (
        ("Original", BASE + 300, "signed-one", {}),
        ("Early", BASE - 300, "signed-one", {}),
        ("TooEarly", BASE - 301, "signed-one", {}),
        ("TooLate", BASE + 301, "signed-one", {}),
        ("Room", BASE + 600, "inboxproof-room-replay", {}),
        ("SignedConflict", BASE + 300, "signed-one", {"extra": " "}),
        ("BodyConflict", BASE + 300, "signed-one", {"integer": 9007199254740994}),
        ("WrongHost", BASE + 300, "signed-one", {"host": "127.0.0.1:8444"}),
    ):
        record, golden[name] = signed(stamp, delivery, **changes)
        messages[name] = compact(record).encode()
    messages["CanonicalConflict"] = messages["Original"]
    golden["CanonicalConflict"] = golden["Original"]
    incomplete = json.loads(messages["Original"])
    incomplete["payload"] = incomplete["payload"][:-1]
    messages["IncompleteFrame"] = compact(incomplete).encode()
    return messages, golden


def replay_connection(stream, support, route, control, owner, messages, stop):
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
            elif action in fragments or action.startswith("Prefix "):
                if action in fragments:
                    piece = fragments[action]
                else:
                    offset = int(action.removeprefix("Prefix "))
                    if not 0 < offset < len(frame):
                        raise ValueError("invalid partial frame offset")
                    piece = frame[:offset]
                stream.sendall(piece)
                record_peer_count(owner, 2)
            else:
                stream.sendall(support["frame"](1, messages[action]))
                record_peer_count(owner, 1)
            peer.sendall(b"K")
            if action in ("Finish", "Lost"):
                return
    raise EOFError("fixture stopped before replay connection shutdown")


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
            if errors:
                for error in errors:
                    print(f"inboxproof relay fixture: {error!r}", file=sys.stderr)
                return 2
            if result.returncode:
                return result.returncode
            expected_connections = bool(connections) if replay_mode else connections == Counter({name: 1 for name in ROOM})
            if not expected_connections:
                print(f"inboxproof relay fixture: unexpected connection totals {connections}", file=sys.stderr)
                return 1
    return 0


if __name__ == "__main__":
    args = sys.argv[1:]
    replay_mode = bool(args and args[0] == "--replay")
    if replay_mode:
        args = args[1:]
    sys.exit(main(args[1:] if args and args[0] == "--" else args, replay_mode))
