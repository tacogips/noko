#!/usr/bin/env python3
"""Exercise native X request selection and durable delivery with a TLS peer."""
import argparse
from contextlib import ExitStack, nullcontext
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
import pwd
from pathlib import Path
import socket
from socketserver import ThreadingMixIn
import ssl
import subprocess
import sys
import tempfile
from time import monotonic_ns
from dataclasses import dataclass
from threading import BoundedSemaphore, Condition, Lock, Thread

from journeys import COLLECTION_JOURNEYS, Journey, exercise_full


@dataclass(frozen=True)
class Reply:
    status: int
    body: object
    location: str = ""

    def __post_init__(self):
        if self.status == 204 and self.body is not None:
            if not isinstance(self.body, bytes) or self.body:
                raise ValueError("scripted HTTP 204 requires an empty body")


class TLS_Server(ThreadingMixIn, HTTPServer):
    def __init__(self, tls):
        self.tls = tls
        self.connections = Condition()
        self.active = 0
        self.slots = BoundedSemaphore(8)
        self.race = None
        super().__init__(("127.0.0.1", 0), Peer)

    def process_request(self, connection, address):
        with self.connections:
            observation = self.race
            identifier = observation.accept() if observation is not None else None
            if not self.slots.acquire(blocking=False):
                if observation is not None:
                    observation.fail("connection limit")
                self.shutdown_request(connection)
                return
            self.active += 1
        try:
            super().process_request(connection, (address, observation, identifier))
        except BaseException:
            self.connection_finished()
            raise

    def process_request_thread(self, connection, address_and_observation):
        address, observation, identifier = address_and_observation
        handshook = False
        try:
            with connection:
                connection.settimeout(10)
                with self.tls.wrap_socket(connection, server_side=True) as secured:
                    handshook = True
                    if observation is not None:
                        secured.x_race = observation, identifier
                    self.finish_request(secured, address)
        except OSError:
            if observation is not None:
                observation.fail("connection or TLS I/O")
            elif handshook:
                self.handle_error(connection, address)
        except Exception:
            if observation is not None:
                observation.fail("peer handler")
            else:
                self.handle_error(connection, address)
        finally:
            self.connection_finished()

    def connection_finished(self):
        with self.connections:
            self.active -= 1
            self.slots.release()
            self.connections.notify_all()

    def drain(self):
        with self.connections:
            if not self.connections.wait_for(lambda: self.active == 0, timeout=10):
                raise RuntimeError("X peer did not drain")


class Peer(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def end_headers(self):
        self.send_header("Connection", "close")
        self.close_connection = True
        super().end_headers()

    def log_message(self, *_args):
        pass

    def exchange(self):
        self.connection.settimeout(10)
        length = int(self.headers.get("Content-Length", "0"))
        if not 0 <= length <= 16 * 1024 * 1024:
            self.send_error(413)
            return
        observed = getattr(self.server, "race", None)
        head_ns = monotonic_ns() if observed is not None else None
        body = self.rfile.read(length)
        received_ns = monotonic_ns() if observed is not None else None
        received_ticket = observed.receive() if observed is not None else None
        authorization = self.headers["Authorization"]
        if authorization:
            # An ambiguous Authorization field must not appear as a valid capture.
            if len(self.headers.get_all("Authorization")) != 1:
                authorization = ""
        with self.server.lock:
            self.server.requests.append(
                (self.command, self.headers["Host"], self.path, body,
                 authorization)
            )
            self.server.content_types.append(self.headers.get("Content-Type", ""))
            reply = self.server.reply
            if self.server.script is not None:
                if self.server.script:
                    reply = self.server.script.pop(0)
                else:
                    self.server.unexpected += 1
                    reply = Reply(500, {})
            elif self.server.pages is not None:
                reply = self.server.pages.get(self.path.split("?")[0])
        if observed is not None:
            observation, identifier = self.connection.x_race
            if observation is not observed:
                raise RuntimeError("X peer observation changed during request")
            if isinstance(reply, bytes) or reply is None:
                observation.fail("unexpected chunked or disconnected race response")
        if isinstance(reply, bytes):
            self.send_response(200)
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            try:
                for byte in reply:
                    self.wfile.write(b"1\r\n" + bytes([byte]) + b"\r\n")
                self.wfile.write(b"0\r\n\r\n")
            except (BrokenPipeError, ConnectionResetError, ssl.SSLError):
                pass
            return
        if reply is None:
            self.connection.shutdown(socket.SHUT_RDWR)
            self.close_connection = True
            return
        response = reply if isinstance(reply, Reply) else Reply(200, reply)
        payload = (response.body if isinstance(response.body, bytes) else
                   b"" if response.body is None else json.dumps(response.body).encode())
        item = None
        if observed is not None:
            if response.location or response.status == 204:
                observed.fail("unexpected race response framing")
            item = observed.response(self, identifier, head_ns, received_ns, received_ticket,
                                     length, body, authorization, response.status, payload)
            if item is None:
                return
        self.send_response(response.status)
        if response.location:
            self.send_header("Location", response.location)
        if response.status == 204:
            self.end_headers()
            return
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)
        if item is not None:
            observed.finished(item)

    do_GET = do_POST = do_PUT = do_DELETE = exchange


def isolated_run(binary, args, root, port, *, data=None, flags=None, fds=()):
    """Always fail closed if the macOS sandbox cannot enforce loopback-only I/O."""
    if port is not None and (type(port) is not int or not 1 <= port <= 65535):
        raise ValueError("X sandbox port must be an integer from 1 to 65535")
    env = {"HOME": str(root), "TMPDIR": str(root), "TMP": str(root), "TEMP": str(root),
           "PATH": "/usr/bin:/bin", "LC_ALL": "C", **(flags or {})}
    real_home = Path(pwd.getpwuid(os.getuid()).pw_dir)
    rules = ["(version 1)", "(allow default)", "(deny network*)", "(deny file-write*)",
             f"(allow file-write* (subpath {json.dumps(str(root))}))",
             '(deny mach-lookup (global-name "com.apple.securityd")'
             ' (global-name "com.apple.securityd.xpc") (global-name "com.apple.secd"))']
    if port is not None:
        # Darwin Seatbelt requires "localhost" for loopback; the peer binds IPv4.
        rules.append(f'(allow network-outbound (remote tcp "localhost:{port}"))')
    for path in (real_home / ".noko", real_home / "Library/Keychains", Path("/Library/Keychains")):
        rules.append(f"(deny file-read* (subpath {json.dumps(str(path))}))")
    command = ["/usr/bin/sandbox-exec", "-p", "\n".join(rules), binary, *map(str, args)]
    return subprocess.run(command, cwd=root, env=env, pass_fds=fds, input=data or b"",
                          capture_output=True, timeout=20, check=False)


def driver_call(driver, session, cert, peer, *args, data=None, now=None, fault=None,
                digest_variant=None, closed=False, raw=False, capability=None, terminal=False):
    flags = {}
    if data is not None:
        flags["NOKO_X_DRIVER_STDIN"] = "1"
    if now is not None:
        flags["NOKO_X_DRIVER_NOW"] = str(now)
    if fault is not None:
        flags["NOKO_X_DRIVER_CUT"] = fault
    if digest_variant is not None:
        flags["NOKO_X_DRIVER_DIGEST_VARIANT"] = digest_variant
    if closed:
        flags["NOKO_X_DRIVER_CLOSED_SINK"] = "1"
    fds = ()
    if capability is not None:
        extra, fds = capability
        flags.update(extra)
    got = isolated_run(driver, (session, cert, peer.server_port, *args), session, peer.server_port,
                       data=data, flags=flags, fds=fds)
    if terminal:
        return got
    assert got.returncode == 0, ("driver process", args[0], got.returncode)
    assert not got.stderr, ("driver diagnostic", args[0])
    assert not any(secret in got.stdout for secret in
                   (b"synthetic-x", b"synthetic-consumer-secret", b"synthetic-user-token",
                    b"synthetic-user-secret")), ("credential echo", args[0])
    return got.stdout if raw else got.stdout.decode().splitlines()


def exercise(driver, session, cert, peer, call):
    def invoke(*args):
        return call(driver, session, cert, peer, *args)

    def wire():
        with peer.lock:
            result = peer.requests[:]
            peer.requests.clear()
            peer.content_types.clear()
        assert all(host == "api.x.com" and token == "Bearer synthetic-x"
                   for _, host, _, _, token in result), "actor audience or credential"
        return [(method, path, body) for method, _, path, body, _ in result]

    def reply(value):
        with peer.lock:
            peer.reply = value

    invoke("setup")
    account = ("account_me", "--account", "xr", "--grant", "account_me", "--select", "id")
    reply({"data": {"id": "9", "username": "synthetic", "privateFixture": "hidden"}})
    got = invoke(*account)
    assert got[0].startswith("0 Complete ")
    assert json.loads(got[1]) == {"id": "9"}
    assert wire() == [
        ("GET", "/2/users/me?user.fields=id%2Cname%2Cusername%2Ccreated_at%2Cdescription%2C"
                "location%2Curl%2Cverified%2Cprofile_image_url%2Cpublic_metrics", b"")
    ]

    effect = ("create_post", "--account", "xw", "--grant", "create_post", "--select", "id",
              "--arguments", '{"text":"Synthetic"}')
    assert invoke(*effect[:-1], '{"text":"one","t\\u0065xt":"two"}', "--plan")[0].startswith("2 Invalid ")
    assert wire() == []
    planned = invoke(*effect, "--plan")
    assert planned[0] == "0 Complete 0 true", planned
    approval = json.loads(planned[1])
    apply = ("--apply", approval["intent"], "--confirm", approval["confirm"])
    assert wire() == []
    changed = invoke(*effect[:-1], '{"text":"Changed"}', *apply)
    assert changed[0].startswith("2 Denied "), changed
    assert wire() == []
    reply({"data": {"id": "42", "text": "Synthetic", "privateFixture": "hidden"}})
    completed = invoke(*effect, *apply)
    assert completed[0] == "0 Complete 1 true", completed
    assert json.loads(completed[2]) == {"id": "42"}
    assert wire() == [("POST", "/2/tweets", b'{"text":"Synthetic"}')]
    status = (*effect[:5], "--status", approval["intent"])
    assert invoke(*status)[0] == "0 Complete 1 true"
    assert invoke(*effect, *apply)[0] == "0 Complete 1 true"
    assert wire() == []

    list_op = ("delete_list", "--account", "xw", "--grant", "delete_list",
               "--select", "deleted", "--arguments", '{"listId":"a/b"}')
    approval = json.loads(invoke(*list_op, "--plan")[1])
    reply(None)
    lost = invoke(*list_op, "--apply", approval["intent"], "--confirm", approval["confirm"])
    assert lost[0].startswith("1 Unknown "), lost
    assert wire() == [("DELETE", "/2/lists/a%2Fb", b"")]
    assert invoke(*list_op[:5], "--status", approval["intent"])[0].startswith("1 Unknown ")
    replaced = json.loads(invoke(*list_op, "--plan")[1])
    assert invoke(*list_op, "--apply", replaced["intent"], "--confirm",
                  replaced["confirm"])[0].startswith("1 Unknown ")
    assert wire() == []

    related = ("follow_list", "--account", "xw", "--grant", "follow_list", "--select", "following",
               "--arguments", '{"listId":"a/b"}', "--reader-account", "xr")
    assert invoke(*related, "--reader-grant", "posts", "--plan")[0].startswith("2 Invalid ")
    assert wire() == []
    reply({"data": {"id": "9"}})
    assert invoke(*related, "--reader-grant", "account_me", "--plan")[0].startswith("0 Complete ")
    assert wire() == [("GET", "/2/users/me?user.fields=id", b"")]

    with peer.lock:
        peer.pages = {
            "/2/users/me": {"data": {"id": "9"}},
            "/2/users/9/following": {"data": [{"id": "7"}, {"id": "8"}]},
            "/2/users/7/tweets": {"data": [
                {"id": "56", "text": "promoted", "created_at": "2026-06-23T03:15:00Z",
                 "promoted_metrics": {"impression_count": 5}},
                {"id": "58", "text": "hidden", "created_at": "2026-06-23T03:14:00Z",
                 "public_metrics": {"impression_count": 0}, "rawFixture": "provider-only"},
            ]},
            "/2/users/8/tweets": {"data": [
                {"id": "58", "text": "duplicate", "created_at": "2026-06-23T03:14:00Z"},
            ]},
        }
    timeline = invoke(
        "following_timeline", "--account", "xr", "--grant", "following_timeline",
        "--arguments", '{"maxUsers":2,"maxResults":2,"maxResultsPerUser":5}',
        "--select", "id,promotionStatus,metrics",
    )
    assert timeline[0].startswith("0 Complete "), timeline
    selected = json.loads(timeline[1])
    assert len(selected["posts"]) == 1 and selected["posts"][0]["id"] == "58", selected
    metrics = selected["posts"][0]["metrics"]
    assert metrics["impressionCount"] == 0 and metrics["repostCount"] is None, selected
    assert "provider-only" not in timeline[1] and "hidden" not in timeline[1]
    assert [(m, path.split("?")[0]) for m, path, _ in wire()] == [
        ("GET", "/2/users/me"), ("GET", "/2/users/9/following"),
        ("GET", "/2/users/7/tweets"), ("GET", "/2/users/8/tweets"),
    ]
    with peer.lock:
        peer.pages = None
    reply(b"\r\n" + '{"data":{"id":"42","text":"à","privateFixture":"hidden"}}'.encode() + b"\r\n")
    streamed = invoke("stream.sample", "--account", "xr", "--grant", "stream.sample",
                      "--arguments", '{"maxEvents":1}', "--select", "id,text")
    assert json.loads(streamed[0]) == {"id": "42", "text": "à"}
    assert streamed[1] == "0 1 Exhausted", streamed
    assert [(m, path.split("?")[0]) for m, path, _ in wire()] == [
        ("GET", "/2/tweets/sample/stream")
    ]


def private_race_report(path):
    """Create evidence exclusively and keep it private even with the caller's usual umask."""
    def create(name, flags):
        return os.open(name, flags | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    return open(path, "x", encoding="utf-8", opener=create)


def main():
    if not __debug__:
        raise RuntimeError("X acceptance requires enabled assertions")
    cli = argparse.ArgumentParser()
    cli.add_argument("--driver", required=True, type=os.path.abspath)
    cli.add_argument("--driver-sha256", help="candidate journey digest from the coordinator's build record")
    cli.add_argument("--noko", type=lambda path: str(Path(path).resolve()))
    cli.add_argument("--work-root", type=Path)
    cli.add_argument("--race-report", type=Path,
                     help="write flushed X race JSONL evidence to a new file (defaults to stdout)")
    cli.add_argument("--collection-journey", choices=COLLECTION_JOURNEYS,
                     help="run one collection journey independently")
    cli.add_argument("--openssl", default="/usr/bin/openssl",
                     type=lambda path: str(Path(path).resolve(strict=True)))
    args = cli.parse_args()
    with tempfile.TemporaryDirectory(prefix="noko-x-offline-", dir=args.work_root) as temp:
        root = Path(temp).resolve()
        session = root / "private"
        session.mkdir(mode=0o700)
        cert, key = root / "ca.pem", root / "key.pem"
        generated = isolated_run(
            args.openssl,
            ("req", "-x509", "-nodes", "-newkey", "rsa:2048", "-subj", "/CN=api.x.com",
             "-addext", "subjectAltName=DNS:api.x.com,DNS:api.twitter.com,DNS:upload.twitter.com",
             "-days", "1", "-keyout", key, "-out", cert),
            root, None,
        )
        assert generated.returncode == 0, "fixture TLS certificate generation failed"
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(certfile=cert, keyfile=key)
        with TLS_Server(tls) as peer:
            peer.lock, peer.requests, peer.reply, peer.pages = Lock(), [], {}, None
            peer.script, peer.unexpected, peer.content_types = None, 0, []
            runner = Thread(target=peer.serve_forever)
            runner.start()
            try:
                if args.collection_journey:
                    name = args.collection_journey
                    COLLECTION_JOURNEYS[name](Journey(args.driver, root / name, cert, peer, driver_call))
                    print(f"X {name} assertions complete")
                    return
                from race_harness import RaceCoordinator
                from race_harness_io import JourneyImage
                with ExitStack() as stack:
                    build_plan = os.environ.get("NOKO_X_DRIVER_BUILD_PLAN")
                    if args.driver_sha256 is None and (build_plan is None or not Path(build_plan).is_file()):
                        # The confinement preflight also exercises setup with a standalone
                        # executable. It provides no journey selection or evidence.
                        driver_call(args.driver, session, cert, peer, "setup")
                    image = JourneyImage(stack, args.driver, args.driver_sha256)

                    def checked_call(driver, *operands, **options):
                        image.check(driver)
                        try:
                            return driver_call(driver, *operands, **options)
                        finally:
                            image.check(driver)

                    exercise(args.driver, session, cert, peer, checked_call)
                    report = (nullcontext(sys.stdout) if args.race_report is None
                              else private_race_report(args.race_report))
                    evidence = stack.enter_context(report)
                    race = RaceCoordinator(evidence, image)
                    try:
                        exercise_full(args.driver, root, cert, peer, checked_call, Reply, race)
                        if args.noko:
                            from cli_probe import exercise_cli
                            exercise_cli(args.noko, root, isolated_run, driver=args.driver, openssl=args.openssl)
                    finally:
                        race.reset_peer(peer)
                        race.controls(args.driver, root / "race-controls", cert, peer, checked_call)
                    if race.failed:
                        raise RuntimeError(f"X race acceptance failed in {len(race.failed)} checks")
                print("X offline driver and TLS assertions complete")
            finally:
                peer.shutdown()
                runner.join()


if __name__ == "__main__":
    main()
