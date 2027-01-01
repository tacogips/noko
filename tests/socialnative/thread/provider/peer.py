"""Exercise the ordinary Threads provider consumer against one local TLS listener."""
import argparse
from dataclasses import dataclass
import json
import os
from pathlib import Path
import signal
import socket
from socketserver import TCPServer
import ssl
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Condition
import time

# Isolated Python omits the script directory. Only trust these fixed siblings.
FIXTURE = Path(__file__).resolve(strict=True).parent
sys.path.insert(0, str(FIXTURE))
from confinement import (
    LIMIT, SEATBELT, Pipes, capture, clean_env, close_output, identity, isolated_python,
    port_number, private_directory, read_exact, require, spawn, stop, within, write_exact,
)
sys.path.pop(0)


HOST = "graph.threads.com"
APP_QUERY = b"fixture+app%2B%26%3D"
BEARER_QUERY = b"fixture+bearer%2B%2F%25%3F"
DEBUG_APP = b"/v1.0/debug_token?input_token=" + APP_QUERY + b"&access_token=" + APP_QUERY
DEBUG_BEARER = b"/v1.0/debug_token?input_token=" + BEARER_QUERY + b"&access_token=" + APP_QUERY
REFRESH = b"/refresh_access_token?grant_type=th_refresh_token&access_token=" + BEARER_QUERY
FUTURE = 4102444800
SCOPES = ["threads_content_publish", "threads_basic"]
SECRETS = (b"fixture app+&=", b"fixture bearer+/%?", b"fixture renewed+/%?",
           APP_QUERY, BEARER_QUERY)
MAX_HEADER = 8192


def debug_reply(*, app="fixture-app", kind="USER", user="100", expiry=FUTURE, scopes=SCOPES):
    return json.dumps({"data": {"is_valid": True, "app_id": app, "type": kind,
                                "user_id": user, "expires_at": expiry, "scopes": scopes}}).encode()


@dataclass(frozen=True)
class Case:
    name: str
    target: bytes | None = None
    body: bytes | None = None
    status: int = 200
    dial: bool = True
    tls_refused: bool = False


CASES = (
    Case("application", DEBUG_APP, debug_reply(kind="APP")),
    Case("bearer", DEBUG_BEARER, debug_reply()),
    Case("expiry", DEBUG_BEARER, debug_reply()),
    Case("refresh", REFRESH, b'{"access_token":"fixture renewed+/%?","expires_in":3600}'),
    Case("webhook", dial=False),
    Case("mismatched-client", dial=False),
    Case("missing-app", dial=False),
    Case("refresh-wrong-client", dial=False),
    Case("wrong-app", DEBUG_APP, debug_reply(kind="APP", app="other")),
    Case("wrong-subject", DEBUG_BEARER, debug_reply(user="101")),
    Case("wrong-scopes", DEBUG_BEARER, debug_reply(scopes=["threads_basic", "unexpected"])),
    Case("extra-scope", DEBUG_BEARER, debug_reply(scopes=SCOPES + ["unexpected"])),
    Case("wrong-expiry", DEBUG_BEARER, debug_reply(expiry=FUTURE + 1)),
    Case("stale", DEBUG_BEARER, debug_reply(expiry=1)),
    Case("bad-ca", tls_refused=True),
    Case("bad-name", tls_refused=True),
    Case("missing-grant", dial=False),
    Case("cancel-before-write"),
    Case("rejected", REFRESH, b'{"error":{"code":190}}', 401),
    Case("malformed", REFRESH, b'{"access_token":'),
    Case("dropped", REFRESH),
)


class Peer(TCPServer):
    def __init__(self, tls):
        self.changed = Condition()
        self.epoch = 0
        self.case = None
        self.accepts = self.handshakes = self.requests = 0
        self.names = []
        self.failed = False
        self.tls = tls
        for config in tls.values():
            config.sni_callback = self.sni
        super().__init__(("127.0.0.1", 0), None)

    def sni(self, _conn, name, _config):
        with self.changed:
            self.names.append(name)
        if name != HOST:
            return ssl.ALERT_DESCRIPTION_UNRECOGNIZED_NAME
        return None

    def service_actions(self):
        with self.changed:
            self.epoch += 1
            self.changed.notify_all()

    def begin(self, case):
        with self.changed:
            require(not self.failed and self.case is None, "unexpected connection between provider cases")
            self.case = case
            self.accepts = self.handshakes = self.requests = 0
            self.names.clear()

    def drain(self):
        with self.changed:
            epoch = self.epoch
            require(self.changed.wait_for(lambda: self.epoch > epoch, timeout=8),
                    "Threads provider peer did not drain")

    def finish(self, case):
        with self.changed:
            require(not self.failed and self.case is case, "Threads provider peer failed for " + case.name)
            require(self.accepts == int(case.dial) and self.names == ([HOST] if case.dial else []),
                    "Threads provider connect or TLS name mismatch for " + case.name)
            if case.dial and not case.tls_refused:
                require(self.handshakes == 1, "Threads provider TLS handshake missing for " + case.name)
            require(self.requests == int(case.target is not None),
                    "Threads provider request count mismatch for " + case.name)
            self.case = None

    def serve(self, conn, case):
        with conn.makefile("rb") as source:
            line = source.readline(MAX_HEADER + 1)
            if not line:
                return
            with self.changed:
                self.requests += 1
            require(case.target is not None and line == b"GET " + case.target + b" HTTP/1.1\r\n",
                    "unexpected request line")
            fields = {}
            remaining = MAX_HEADER - len(line)
            while True:
                line = source.readline(remaining + 1)
                require(0 < len(line) <= remaining and line.endswith(b"\r\n"), "invalid request header")
                remaining -= len(line)
                if line == b"\r\n":
                    break
                name, colon, value = line[:-2].partition(b":")
                require(bool(name and colon), "invalid request field")
                fields.setdefault(name.lower(), []).append(value.strip())
            require(fields.get(b"host") == [HOST.encode()] and b"authorization" not in fields and
                    fields.get(b"content-length", [b"0"]) == [b"0"] and b"transfer-encoding" not in fields,
                    "request authority, credential carriage or body mismatch")
        if case.body is None:
            conn.shutdown(socket.SHUT_RDWR)
            return
        response = (f"HTTP/1.1 {case.status} {'OK' if case.status == 200 else 'Unauthorized'}\r\n"
                    f"Content-Length: {len(case.body)}\r\n"
                    "Content-Type: application/json\r\nConnection: close\r\n\r\n").encode()
        conn.sendall(response + case.body)

    def process_request(self, request, address):
        # Process one connection at a time. The foreground owner drains and joins
        # this worker before closing the listener or deleting the private root.
        with self.changed:
            case = self.case
            self.accepts += 1
        try:
            with request:
                require(case is not None and case.dial and address[0] == "127.0.0.1",
                        "unexpected peer connection")
                request.settimeout(5)
                with self.tls.get(case.name, self.tls["default"]).wrap_socket(
                    request, server_side=True
                ) as conn:
                    with self.changed:
                        self.handshakes += 1
                    self.serve(conn, case)
        except (ssl.SSLError, ConnectionResetError):
            if case is None or not case.tls_refused:
                with self.changed:
                    self.failed = True
        except (RuntimeError, OSError):
            with self.changed:
                self.failed = True

    def handle_error(self, _request, _address):
        # A generic receipt keeps query strings and synthetic secrets out of logs.
        with self.changed:
            self.failed = True


CERTIFICATES = (("peer", HOST), ("wrong-name", "wrong-name.test"), ("wrong-ca", HOST))
DONE_LIMIT = 25


class Run:
    """Own the two possible live roles and all launcher-held pipe ends."""

    def __init__(self, root, driver, openssl):
        self.python = Path(sys.executable).resolve(strict=True)
        self.inputs = {}
        for path, executable in (
            (driver, True), (openssl, True), (self.python, True), (SEATBELT, True),
            (FIXTURE / "peer.py", False), (FIXTURE / "listener.py", False),
            (FIXTURE / "confinement.py", False),
        ):
            require(not within(path, root), "fixture input inside the run tree")
            self.inputs[path] = executable, identity(path, executable=executable)
        tools = (driver, openssl, self.python, SEATBELT)
        require(len({self.inputs[path][1][:2] for path in tools}) == len(tools),
                "fixture executable roles overlap")
        self.pipes = Pipes()
        self.listener = self.active = None
        self.cancelled = False
        self.role = "launch"

    def cancel(self, _signum, _frame):
        self.cancelled = True

    def watch(self):
        require(not self.cancelled, "fixture cancelled")
        if self.listener is not None:
            require(self.listener.poll() is None,
                    f"listener exited before cleanup (exit {self.listener.returncode})")
            for stream in (self.listener.stdout, self.listener.stderr):
                try:
                    data = os.read(stream.fileno(), 1)
                except (BlockingIOError, InterruptedError):
                    continue
                raise RuntimeError("unexpected listener output" if data else
                                   "listener closed output before cleanup")

    def launch(self, binary, args, cwd, **options):
        self.watch()
        require(binary in self.inputs and self.inputs[binary][0], "unapproved fixture executable")
        for path, (executable, expected) in self.inputs.items():
            require(identity(path, executable=executable) == expected, "fixture input changed")
        self.watch()
        return spawn(binary, args, cwd, **options)

    def child(self, binary, args, cwd, deadline, *, port=None):
        require(time.monotonic() < deadline, "fixture child deadline expired")
        self.active = self.launch(binary, args, cwd, port=port)
        stdout, stderr = capture(self.active, deadline, self.watch)
        status = self.active.wait()
        close_output(self.active)
        self.active = None
        require(all(value not in stdout + stderr for value in SECRETS), "fixture secret escaped diagnostics")
        return status, stdout, stderr

    def cleanup(self):
        try:
            self.pipes.close_all()
        finally:
            try:
                if self.active is not None:
                    stop(self.active, 0)
                    self.active = None
            finally:
                if self.listener is not None:
                    stop(self.listener, LIMIT)
                    self.listener = None


def certificates(openssl: Path, root: Path, run: Run) -> None:
    storage = root / "certificates"
    storage.mkdir(mode=0o700)
    for label, name in CERTIFICATES:
        run.role = "OpenSSL " + label
        cert, key = storage / (label + ".pem"), storage / (label + ".key")
        status, _, _ = run.child(
            openssl, ("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", f"/CN={name}",
                      "-addext", f"subjectAltName=DNS:{name}", "-days", "1", "-out", cert, "-keyout", key),
            storage, time.monotonic() + LIMIT,
        )
        require(status == 0, f"certificate generation failed (exit {status})")
        identity(cert)
        identity(key)


def start_listener(root: Path, ends: tuple[tuple[int, int], ...], run: Run) -> subprocess.Popen[bytes]:
    scratch = root / "listener"
    scratch.mkdir(mode=0o700)
    fds = tuple(fd for pair in ends for fd in pair)
    require(len(fds) == len(set(fds)) == 2 * len(CASES) and set(fds) <= run.pipes.open,
            "invalid listener pipe ownership")
    run.listener = run.launch(run.python, ("-IB", FIXTURE / "listener.py", *fds), scratch,
                              listener=True, fds=fds)
    for fd in fds:
        run.pipes.close(fd)
    for stream in (run.listener.stdout, run.listener.stderr):
        os.set_blocking(stream.fileno(), False)
    return run.listener


def run_case(driver: Path, root: Path, port: int, case: Case, run: Run, deadline: float) -> None:
    port_number(port)
    home = root / case.name
    home.mkdir(mode=0o700)
    label = {"bad-ca": "wrong-ca", "bad-name": "wrong-name"}.get(case.name, "peer")
    trust = root / "certificates" / (label + ".pem")
    status, stdout, stderr = run.child(driver, (trust, str(port), case.name), home,
                                       min(deadline, time.monotonic() + LIMIT),
                                       port=port if case.dial else None)
    require(status == 0 and stdout == b"provider case passed\n" and not stderr,
            f"provider consumer failed (exit {status})")


def readiness(fd, *, first, watch):
    message = read_exact(fd, 3 if first else 1, time.monotonic() + LIMIT, watch)
    require(message[:1] == b"R", "wrong fixture readiness tag")
    if first:
        return port_number(int.from_bytes(message[1:], "big"))
    return None


def exchange(driver, root, run):
    ready_reads, done_writes, listener_fds = [], [], []
    for _ in CASES:
        ready_read, ready_write = run.pipes.pair()
        done_read, done_write = run.pipes.pair()
        ready_reads.append(ready_read)
        done_writes.append(done_write)
        listener_fds.append((ready_write, done_read))
    listener = start_listener(root, tuple(listener_fds), run)
    for index, (case, ready, done) in enumerate(zip(CASES, ready_reads, done_writes)):
        run.role = f"row {index + 1} {case.name}"
        observed_port = readiness(ready, first=index == 0, watch=run.watch)
        run.pipes.close(ready)
        if index == 0:
            port = observed_port
        deadline = time.monotonic() + DONE_LIMIT
        run_case(driver, root, port, case, run, deadline)
        # The final writer may close only after its byte has been sent.
        write_exact(done, b"D", deadline, run.watch)
        run.pipes.close(done)

    run.role = "listener exit"
    stdout, stderr = capture(listener, time.monotonic() + LIMIT,
                             lambda: require(not run.cancelled, "fixture cancelled"), limit=0)
    status = listener.wait()
    close_output(listener)
    run.listener = None
    require(status == 0 and not stdout and not stderr, f"listener failed (exit {status})")


def exercise(driver: Path, root: Path, openssl: Path) -> None:
    run = Run(root, driver, openssl)
    signals = (signal.SIGINT, signal.SIGTERM)
    previous = {sig: signal.signal(sig, run.cancel) for sig in signals}
    try:
        try:
            certificates(openssl, root, run)
            run.role = "listener startup"
            exchange(driver, root, run)
        except (RuntimeError, OSError) as error:
            outstanding = (("child", run.active), ("listener", run.listener))
            run.cleanup()
            receipts = "".join(f" ({role} exit {child.returncode})"
                               for role, child in outstanding if child is not None)
            detail = (f"fixture I/O failure ({type(error).__name__})"
                      if isinstance(error, OSError) else str(error))
            raise RuntimeError(f"{run.role}: {detail}{receipts}") from None
        finally:
            run.cleanup()
        require(not run.cancelled, "fixture cancelled")
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)


class Arguments(argparse.ArgumentParser):
    def error(self, _message):
        self.exit(2, "invalid Threads provider fixture arguments\n")


def main():
    parser = Arguments(description=__doc__)
    parser.add_argument("driver", type=Path)
    parser.add_argument("--work-root", required=True, type=Path)
    parser.add_argument("--openssl", default="/usr/bin/openssl", type=Path)
    args = parser.parse_args()
    isolated_python()
    require(sys.platform == "darwin", "Threads provider fixture requires Darwin Seatbelt")
    os.umask(0o077)
    private_directory(Path.cwd())
    home = private_directory(Path(os.environ["HOME"]))
    tmp = private_directory(Path(os.environ["TMPDIR"]))
    # Darwin may inject this metadata even when the exec environment is exact.
    os.environ.pop("__CF_USER_TEXT_ENCODING", None)
    require(os.environ == clean_env(home, tmp),
            "Threads provider launcher requires a clean private environment")
    with TemporaryDirectory(prefix="threads-provider-", dir=private_directory(args.work_root)) as work:
        exercise(args.driver, Path(work), args.openssl)
    print(f"Threads provider peer observed {len(CASES)} cases")


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyError) as error:
        sys.exit("Threads provider fixture setup or cleanup failed (" + type(error).__name__ + ")")
    except RuntimeError as error:
        sys.exit(str(error))
