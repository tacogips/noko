"""Run the checked binaries offline in separate, trusted private fixtures."""

import argparse
import base64
from contextlib import contextmanager, ExitStack
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import pty
import pwd
import re
import select
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import termios
import time

ROOT = Path(__file__).resolve().parents[2]
TESTS = ROOT / "tests"
sys.path.extend(map(str, (Path(__file__).resolve().parent, ROOT / "scripts", TESTS,
                          TESTS / "terminal_control", TESTS / "local_web", TESTS / "app_shell")))
from check_modes import noko
from harness import close_to, require_drawn, same
from owner import announced_port, decode_reply
from private_scratch import private_scratch, unsafe_ancestor
from pty_check import Screen
from wire import parse, read_all
from workflow import cancel_and_reopen, resume_and_continue

PROCESS_LIMIT = 60
IO_LIMIT = 10
STREAM_LIMIT = 1024 * 1024
FILE_LIMIT = 16 * 1024 * 1024
SYSTEM_ENV = {"PATH": "/usr/bin:/bin", "LANG": "C", "LC_ALL": "C"}
SANDBOX = "/usr/bin/sandbox-exec"


class ObservationError(Exception):
    pass


class ContainmentError(Exception):
    pass


def require(condition, observation):
    if not condition:
        raise ObservationError(observation)


def control(check, clean, faulty, diagnostic):
    check(clean)
    try:
        check(faulty)
    except ObservationError as error:
        require(str(error) == diagnostic, f"control expected {diagnostic}, observed {error}")
    else:
        raise ObservationError(f"control survived: {diagnostic}")
    check(clean)
    print(f"  rejected {diagnostic}", flush=True)


def private(path):
    try:
        info = path.lstat()
        trusted = (stat.S_ISDIR(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o700
                   and info.st_uid == os.geteuid() and unsafe_ancestor(path / "x") is None)
    except OSError as error:
        raise ContainmentError("could not verify fixture directory ancestry") from error
    if not trusted:
        raise ContainmentError("fixture directory has unsafe ownership, mode or ancestry")
    return path


def scratch_command(argv, **kwargs):
    env = dict(SYSTEM_ENV)
    if kwargs.get("env") and "ODIN_BUILD_ROOT" in kwargs["env"]:
        env["ODIN_BUILD_ROOT"] = kwargs["env"]["ODIN_BUILD_ROOT"]
    command = ["/usr/bin/getconf", *argv[1:]] if argv[0] == "getconf" else [argv[0], "-IB", *argv[2:]]
    kwargs.update(env=env, timeout=IO_LIMIT, stderr=subprocess.PIPE)
    return subprocess.run(command, **kwargs)


@contextmanager
def owned_scratch(preferred, run=scratch_command, *, allowed=None):
    if allowed is None:
        allowed = preferred
        if unsafe_ancestor(preferred / "x") is not None:
            raise ContainmentError("configured scratch root is unsafe")
    try:
        leaf = private_scratch(preferred, run=run)
    except (SystemExit, OSError, subprocess.SubprocessError) as error:
        raise ContainmentError("could not allocate trusted scratch") from error
    try:
        if not leaf.is_relative_to(allowed):
            raise ContainmentError("fixture escaped the approved build root")
        yield private(leaf)
    finally:
        # The helper also registers cleanup at exit. Verify cleanup here so it counts in the result.
        try:
            shutil.rmtree(leaf)
            if os.path.lexists(leaf):
                raise ContainmentError("owned scratch remains after cleanup")
        except OSError as error:
            raise ContainmentError("failed to remove owned scratch") from error


def read_fixture(path, limit=FILE_LIMIT):
    descriptor = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(descriptor, "rb") as file:
        require(stat.S_ISREG(os.fstat(file.fileno()).st_mode), "fixture read expected a regular file")
        data = file.read(limit + 1)
    require(len(data) <= limit, "fixture file exceeded limit")
    return data

class Fixture:
    def __init__(self, root, binary, evidence, readonly=False):
        self.root, self.binary = root, binary
        self.evidence, self.readonly = evidence, readonly
        self.home = self.directory("home")
        self.cwd = self.directory("cwd")
        self.tmp = self.directory("tmp")
        self.env = dict(SYSTEM_ENV, HOME=str(self.home), TMPDIR=str(self.tmp), TMP=str(self.tmp), TEMP=str(self.tmp))
        self.directories = [self.home, self.cwd, self.tmp]
        for suffix in ("CONFIG", "DATA", "STATE", "CACHE"):
            directory = self.directory(suffix.lower())
            self.directories.append(directory)
            self.env[f"XDG_{suffix}_HOME"] = str(directory)

    def directory(self, name):
        path = self.root / name
        path.mkdir(mode=0o700)
        return private(path)

    require = staticmethod(require)
    control = staticmethod(control)

    @staticmethod
    def contain(condition, diagnostic):
        if not condition:
            raise ContainmentError(diagnostic)

    def read(self, path, limit=FILE_LIMIT):
        require(path.resolve(strict=True).is_relative_to(self.root), "result path escaped fixture")
        return read_fixture(path, limit)

    @staticmethod
    def document(data):
        value = decode_reply(data)
        require(isinstance(value, dict), "expected one JSON object")
        return value

    def capture(self, **event):
        with self.evidence.open("a", encoding="utf-8") as out:
            print(json.dumps(event, sort_keys=True), file=out)

    def profile(self, console):
        account = Path(pwd.getpwuid(os.geteuid()).pw_dir)
        literal = lambda path: json.dumps(str(path), ensure_ascii=False)
        rules = [
            "(version 1)", "(allow default)", "(deny network*)", "(deny file-write*)",
            f"(allow file-write* (subpath {literal(self.root)}) (literal \"/dev/null\"))",
            f"(deny file-read* (subpath {literal(account / '.noko')})"
            f" (subpath {literal(account / 'Library/Keychains')})"
            ' (subpath "/Library/Keychains"))',
            '(deny mach-lookup (global-name "com.apple.securityd")'
            ' (global-name "com.apple.securityd.xpc") (global-name "com.apple.secd"))',
        ]
        if self.readonly:
            directories = [path for key, path in self.env.items()
                           if key == "HOME" or key.startswith("XDG_")]
            rules.append("(deny file-write* " + " ".join(f"(subpath {literal(p)})" for p in directories) + ")")
        if console:
            # Seatbelt's local address selector spells loopback "localhost".
            # The live listener is independently required to be IPv4 loopback.
            rules += ['(allow network-bind (local tcp "localhost:*"))',
                      '(allow network-inbound (local tcp "localhost:*"))']
        return "\n".join(rules)

    @contextmanager
    def child(self, label, binary, *args, stdin=subprocess.DEVNULL,
              stdout=subprocess.PIPE, stderr=subprocess.PIPE, console=False):
        for directory in self.directories:
            private(directory)
        # A separate group stays in the foreground job and lets failure cleanup
        # reach a storage worker or responder that has inherited a pipe.
        argv = [str(binary), *map(str, args)]
        profile = self.profile(console)
        process = subprocess.Popen([SANDBOX, "-p", profile, *argv], cwd=self.cwd, env=self.env,
                                   stdin=stdin, stdout=stdout, stderr=stderr, process_group=0)
        try:
            self.capture(event="launch", label=label, argv=argv, pid=process.pid,
                         sandbox_sha256=hashlib.sha256(profile.encode()).hexdigest())
            yield process
        finally:
            try:
                if process.poll() is None:
                    self.kill_group(process)
                process.wait(timeout=IO_LIMIT)
                if self.kill_group(process):
                    raise ContainmentError(f"{label} left a child running")
            except (OSError, subprocess.TimeoutExpired) as error:
                raise ContainmentError(f"could not reap {label}") from error
            finally:
                for stream in (process.stdout, process.stderr):
                    if stream is not None:
                        stream.close()
                self.capture(event="exit", label=label, pid=process.pid, status=process.returncode)
                print(f"  {label}: exit {process.returncode}", flush=True)

    @staticmethod
    def kill_group(process):
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            return False
        return True

    def run(self, label, binary, *args, exit_code=0):
        with self.child(label, binary, *args) as process:
            out, err = collect(process, label, PROCESS_LIMIT)
            self.capture(event="streams", label=label, expected_status=exit_code, observed_status=process.returncode,
                         stdout_base64=base64.b64encode(out).decode(), stderr_base64=base64.b64encode(err).decode())
            require(process.returncode == exit_code,
                    f"{label} expected exit {exit_code}, observed {process.returncode}")
            return subprocess.CompletedProcess(label, process.returncode, out, err)

    def cli(self, *args, exit_code=0):
        return self.run("noko " + " ".join(map(str, args[:2])), self.binary, *args, exit_code=exit_code)


def collect(process, label, timeout):
    deadline = time.monotonic() + timeout
    streams = {process.stdout.fileno(): bytearray(), process.stderr.fileno(): bytearray()}
    pending = set(streams)
    while pending:
        remaining = deadline - time.monotonic()
        require(remaining > 0, f"{label} timed out")
        ready, _, _ = select.select(list(pending), [], [], remaining)
        for fd in ready:
            buffer = streams[fd]
            data = os.read(fd, min(65536, STREAM_LIMIT + 1 - len(buffer)))
            if data:
                buffer.extend(data)
                require(len(buffer) <= STREAM_LIMIT, f"{label} output exceeded limit")
            else:
                pending.remove(fd)
    remaining = deadline - time.monotonic()
    try:
        process.wait(timeout=max(0, remaining))
    except subprocess.TimeoutExpired:
        raise ObservationError(f"{label} timed out") from None
    return tuple(bytes(buffer) for buffer in streams.values())



def fallback(fixture):
    shared = fixture.directory("shared")
    # Only this newly created child is changed. Never chmod a shared ancestor.
    shared.chmod(0o770)
    if unsafe_ancestor(shared / "x") != shared:
        raise ContainmentError("group-writable scratch control is ineffective")
    sibling = fixture.directory("fallback")

    def local_fallback(argv, **kwargs):
        if argv[0] == "getconf":
            return subprocess.CompletedProcess(argv, 0, os.fsencode(sibling) + b"\n")
        return scratch_command(argv, **kwargs)

    with owned_scratch(shared, run=local_fallback, allowed=sibling) as chosen:
        if chosen.is_relative_to(shared):
            raise ContainmentError("scratch did not escape the group-writable subtree")

    blocked = """import errno, socket, sys
from pathlib import Path
def denied(action):
    try:
        action()
    except OSError as error:
        assert error.errno in (errno.EPERM, errno.EACCES), error.errno
    else:
        raise AssertionError("sandbox allowed the operation")
denied(lambda: socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=2))
denied(lambda: Path(sys.argv[2]).write_text("blocked"))
denied(lambda: (Path.home() / "blocked").write_text("blocked"))
Path("allowed").write_text("private")
"""
    fixture.readonly = True
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        try:
            outside = fixture.evidence.with_suffix(".blocked")
            result = fixture.run("sandbox controls", Path(sys.executable), "-IB", "-c", blocked,
                                 listener.getsockname()[1], outside)
            require(not result.stdout and not result.stderr, "sandbox probe streams")
            require(not select.select([listener], [], [], 0)[0], "sandbox reached the listener")
            require(not outside.exists(), "sandbox wrote outside scratch")
            empty_home(fixture)
        except ObservationError as error:
            raise ContainmentError("offline sandbox did not enforce network and write restrictions") from error


def google_message(service):
    return ('There is no Google sign-in for "google-personal". '
            f'Run: noko google auth login --account google-personal --service {service}')


def gmail(fixture):
    result = fixture.cli("gmail", "profile", exit_code=3)
    require(result.stdout == b'{"ok":false,"status":"denied"}\n', "Gmail denial on stdout")
    exact = f"noko gmail: {google_message('gmail:reader')}\n"
    reason(result.stderr, exact.encode(), "gmail", b"gmail:reader", b"gmail:writer")
    empty_home(fixture)


def google_read(fixture, args, service):
    result = fixture.cli(*args, exit_code=4)
    require(result.stdout == b"", "Google denial wrote stdout")
    lines = result.stderr.splitlines(keepends=True)
    require(len(lines) == 1 and lines[0].endswith(b"\n"), "expected one stderr JSON error line")
    message = google_message(service)
    expected = json.dumps({"error": {"code": "AUTH_REQUIRED", "message": message}},
                          separators=(",", ":")).encode() + b"\n"
    reason(result.stderr, expected, args[0], service.encode(), b"test:wrong")
    empty_home(fixture)


def notion(fixture):
    result = fixture.cli("notion", "page", '{"id":"00000000-0000-4000-8000-000000000001"}', exit_code=4)
    require(result.stderr == b"", "Notion denial wrote stderr")
    message = 'The account "default" is not signed in. Run: noko notion auth login --account default'
    expected = json.dumps({"data": None, "errors": [{"code": "AUTH_REQUIRED", "message": message}], "ok": False},
                          separators=(",", ":")).encode() + b"\n"
    reason(result.stdout, expected, "notion", b"--account default", b"--account other")
    empty_home(fixture)


def reason(observed, expected, case, needle, replacement):
    code = "refusal.reason/" + case
    control(lambda value: require(value == expected, code),
            observed, observed.replace(needle, replacement, 1), code)


def empty_home(fixture):
    require(not any(fixture.home.iterdir()), "a signed-out read changed HOME")
    for name, path in fixture.env.items():
        if name.startswith("XDG_"):
            require(not any(Path(path).iterdir()), "a signed-out read changed XDG state")


class Terminal:
    """Drive just the interactive path, using the existing independent screen reader."""

    def __init__(self, master, process):
        self.master, self.process = master, process
        self.screen = Screen(12, 80)
        self.raw = bytearray()

    def read(self, seconds):
        if select.select([self.master], [], [], seconds)[0]:
            data = os.read(self.master, 65536)
            require(data, "PTY closed early")
            self.raw.extend(data)
            require(len(self.raw) <= 1024 * 1024, "PTY output exceeded limit")
            self.screen.feed(data)
            return True
        return False

    def until(self, predicate, observation):
        deadline = time.monotonic() + IO_LIMIT
        while not predicate():
            remaining = deadline - time.monotonic()
            require(remaining > 0 and self.process.poll() is None, observation)
            self.read(min(remaining, 0.1))

    def footer(self, text):
        self.until(lambda: self.screen.footer() == text.ljust(self.screen.cols), f"expected PTY footer {text!r}")

    def selected(self):
        rows = [self.screen.row(row).split() for row in range(self.screen.rows)
                if self.screen.row(row).startswith("> ")]
        return rows[0][2] if len(rows) == 1 and len(rows[0]) >= 3 else None

    def send(self, data):
        require(select.select([], [self.master], [], IO_LIMIT)[1], "PTY was not writable")
        require(os.write(self.master, data) == len(data), "short PTY write")

    def exit(self):
        deadline = time.monotonic() + IO_LIMIT
        while self.process.poll() is None:
            remaining = deadline - time.monotonic()
            require(remaining > 0, "PTY child did not quit")
            self.read(min(remaining, 0.1))
        while self.read(0):
            require(time.monotonic() < deadline, "PTY drain exceeded deadline")
        require(self.process.returncode == 0, f"tui expected exit 0, observed {self.process.returncode}")
        modes = [b"\x1b[?1049h", b"\x1b[?2004h", b"\x1b[?2004l", b"\x1b[?1049l"]
        require(all(self.raw.count(mode) == 1 for mode in modes)
                and [self.raw.index(mode) for mode in modes] == sorted(self.raw.index(mode) for mode in modes),
                "alternate-screen and bracketed-paste modes were not paired in order")


def snapshot(store):
    files, remaining = {}, FILE_LIMIT
    for path in store.rglob("*"):
        require(not path.is_symlink(), "unexpected link in terminal store")
        if path.is_file():
            require(len(files) < 256, "terminal store has too many files")
            data = read_fixture(path, remaining)
            remaining -= len(data)
            files[path.relative_to(store)] = data
    return files


def terminal(fixture):
    store = fixture.directory("store")
    args = ("--store", store, "--run-id", 1)
    for verb, tail in (("run", (ROOT / "examples/workflows/fanout.json",)), ("status", ())):
        result = fixture.cli("workflow", verb, *args, *tail)
        view = fixture.document(result.stdout)
        require(not result.stderr and view.get("id") == "1" and view.get("terminal", {}).get("cause") == "succeeded",
                f"fanout {verb} did not report success")
    files = snapshot(store)
    require(files, "terminal test store is empty")

    with ExitStack() as stack:
        master, slave = pty.openpty()
        stack.callback(os.close, master)
        stack.callback(os.close, slave)
        os.set_blocking(master, False)
        saved = termios.tcgetattr(slave)
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 12, 80, 0, 0))
        error = stack.enter_context(tempfile.TemporaryFile(dir=fixture.tmp))
        with fixture.child("noko tui", fixture.binary, "tui", *args, stdin=slave, stdout=slave,
                           stderr=error) as process:
            session = Terminal(master, process)
            hints = "j/k move   r refresh   q quit   / find"
            session.footer(hints)
            require(session.selected() == "1", "PTY did not select run 1")
            session.send(b"/")
            session.footer("Find> ")
            prefix = len(session.raw)
            session.send(b"a")
            session.footer("Find> a")
            # Feed the observed rendering through the same independent decoder.
            raw = bytes(session.raw)

            def search_footer(transcript):
                screen = Screen(12, 80)
                screen.feed(transcript)
                return screen.footer()

            require(len(raw) - prefix <= 8192, "PTY search update exceeded limit")
            variants = (raw[:i] + b"b" + raw[i + 1:] for i in range(prefix, len(raw)) if raw[i] == ord("a"))
            changed = [candidate for candidate in variants if search_footer(candidate) == "Find> b".ljust(80)]
            require(len(changed) == 1, "could not isolate the echoed search character")
            control(lambda transcript: require(search_footer(transcript) == "Find> a".ljust(80), "terminal.search"),
                    raw, changed[0], "terminal.search")
            session.send(b"\x07")
            session.footer(hints)
            require(session.selected() == "1", "cancelling search changed selection")
            session.send(b"q")
            session.exit()
            require(os.fstat(error.fileno()).st_size == 0, "tui wrote stderr")
            require(termios.tcgetattr(slave) == saved, "tui did not restore terminal attributes")
            fixture.capture(event="pty", stdout_base64=base64.b64encode(session.raw).decode(),
                            stderr_base64="", inputs=["/", "a", "Ctrl-G", "q"], selected="1")
    require(snapshot(store) == files, "terminal interaction changed the store")
    fixture.capture(event="terminal.store", files={
        str(path): hashlib.sha256(data).hexdigest() for path, data in sorted(files.items())})


def console_read(port, path, expected_status, no_store=True, method="GET", headers=(), payload=b""):
    lines = [f"{method} {path} HTTP/1.1", f"Host: 127.0.0.1:{port}", "Connection: close", *headers]
    if payload:
        lines.append(f"Content-Length: {len(payload)}")
    request = "\r\n".join([*lines, "", ""]).encode("ascii") + payload
    deadline = time.monotonic() + IO_LIMIT
    with socket.create_connection(("127.0.0.1", port), timeout=IO_LIMIT) as connection:
        connection.settimeout(max(0.001, deadline - time.monotonic()))
        connection.sendall(request)
        raw = read_all(connection, limit=65536, seconds=deadline - time.monotonic())
    status, headers, body = parse(raw)
    require(status == expected_status, f"{path}: expected HTTP {expected_status}, observed {status}")
    expected = ["Content-Type: application/json", f"Content-Length: {len(body)}", "Connection: close",
                "X-Content-Type-Options: nosniff", "X-Frame-Options: DENY", "Referrer-Policy: no-referrer"]
    if no_store:
        expected.append("Cache-Control: no-store")
    require(headers == expected, f"{path}: HTTP response framing differs")
    value = Fixture.document(body)
    require(body == json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(",", ":")).encode(),
            f"{path}: response bytes differ")
    return value


def verify_listener(fixture, server, port):
    result = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-p", str(server.pid),
                             "-iTCP", "-sTCP:LISTEN", "-Fpn"],
                            cwd=fixture.cwd, env=fixture.env, stdin=subprocess.DEVNULL,
                            capture_output=True, timeout=IO_LIMIT)
    fields = [line for line in result.stdout.splitlines() if not re.fullmatch(rb"f[0-9]+", line)]
    require(result.returncode == 0 and not result.stderr and fields ==
            [f"p{server.pid}".encode(), f"n127.0.0.1:{port}".encode()],
            "readiness listener did not belong to the announced loopback process")


def console(fixture, source=None):
    state = fixture.home / ".noko"
    record = state / "serve-web.json"
    args = ("--console-source", source) if source else ()
    with fixture.child("noko serve", fixture.binary, "serve", "--port", "0", *args, console=True) as server:
        try:
            port = announced_port(server.stdout.fileno(), seconds=IO_LIMIT)
        except AssertionError as error:
            if server.poll() is not None:
                out, err = collect(server, "noko serve startup", IO_LIMIT)
                streams = {"stdout": out, "stderr": err}
                for name, data in streams.items():
                    streams[name] = base64.b64encode(re.sub(rb"[0-9a-f]{64}", b"<console-token>", data)).decode()
                fixture.capture(event="console.startup_failed", status=server.returncode, streams_base64=streams)
            raise ObservationError(f"console.readiness: {error}") from None
        verify_listener(fixture, server, port)
        private(state)
        for path in (record, state / "serve-web.lock"):
            info = path.lstat()
            if not (stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600
                    and info.st_uid == os.geteuid()):
                raise ContainmentError("serve state record or lock is not private")
        info = fixture.document(read_fixture(record, 4096))
        probe = info.get("probe_token", "")
        require(same(info, {"host": "127.0.0.1", "pid": server.pid, "port": port, "probe_token": probe})
                and re.fullmatch(r"[0-9a-f]{64}", probe), "serve state record identity or probe token shape")
        require(same(console_read(port, "/healthz", 200, no_store=False), {"serviceName": "noko"}), "health service")
        bootstrap = console_read(port, "/api/v1/bootstrap", 200)
        csrf = bootstrap.get("csrfToken", "")
        require(re.fullmatch(r"[0-9a-f]{64}", csrf) and csrf != probe, "distinct bootstrap CSRF token")
        require(same(bootstrap, {
            "apiVersion": "v1", "capabilities": ["workflows"], "csrfToken": csrf, "hostKind": "server",
            "profile": "default", "revision": 0,
            "server": {"boundPort": port, "configuredPort": port, "isEnabled": True, "restartRequired": False,
                       "revision": 0, "state": "running"},
        }), "bootstrap provider, profile, port or running state")
        sources = "/api/v1/workflows/sources"
        listing = console_read(port, sources, 200)
        require(same(listing, {
            "directories": [], "discovered": [{"sourceId": "report", "workflowId": "report"}] if source else [],
            "profile": "default", "projectDirectories": [],
            "repositories": [], "revision": 2,
        }), "workflow sources did not describe the expected default profile at revision 2")
        fixture.capture(event="console.readiness", port=port, pid=server.pid,
                        announcement=f"http://127.0.0.1:{port}\n",
                        record=dict(info, probe_token="<probe-token>"),
                        bootstrap=dict(bootstrap, csrfToken="<csrf-token>"), listing=listing)
        if source:
            definition_path = sources + "/report/definition"
            document = console_read(port, definition_path, 200)
            expected = {"edges": 0, "nodes": 1, "profile": "default", "revision": 2,
                        "sourceId": "report", "steps": 1, "workflowId": "report"}
            control(lambda value: require(same(value, expected), "console.definition"),
                    document, dict(document, workflowId="neighbor"), "console.definition")
            before = snapshot(fixture.home)
            headers = (f"X-Noko-CSRF: {csrf}", "X-Noko-Profile: default", "Content-Type: application/json")
            denied = tuple(console_read(port, "/api/v1/instances", 403, method="POST", headers=sent,
                                        payload=b"{}") for sent in ((f"Origin: http://127.0.0.1:{port}", *headers), headers))
            control(lambda value: require(same(value, ({"error": "writes_disabled"}, {"error": "invalid_origin"})),
                                          "console.denial"),
                    denied, denied[::-1], "console.denial")
            require(snapshot(fixture.home) == before and console_read(port, sources, 200) == listing
                    and console_read(port, definition_path, 200) == document, "denied action changed state")
            fixture.capture(event="console.linked", definition=document, denials=denied)
        else:
            missing = console_read(port, sources + "/nonexistent-source/definition", 404)
            require(same(missing, {
            "error": {"code": "workflow_source_not_found", "message": "Workflow source was not found"},
            "revision": 2,
            }), "missing definition did not return the revision 2 error envelope")
            fixture.capture(event="console.missing", definition=missing)

        with socket.create_connection(("127.0.0.1", port), timeout=IO_LIMIT) as partial:
            partial.sendall(b"GET /healthz HTTP/1.1\r\n")
        require(same(console_read(port, "/healthz", 200, no_store=False), {"serviceName": "noko"}), "health after disconnect")

        server.send_signal(signal.SIGINT)
        out, err = collect(server, "noko serve", IO_LIMIT)
        fixture.capture(event="console.shutdown", status=server.returncode,
                        stdout_base64=base64.b64encode(out).decode(), stderr_base64=base64.b64encode(err).decode())
        require(server.returncode == 0 and not out and not err, "serve did not shut down cleanly on SIGINT")
    require(not os.path.lexists(record), "serve left its state record after SIGINT")
    with socket.socket() as probe:
        probe.settimeout(IO_LIMIT)
        require(probe.connect_ex(("127.0.0.1", port)) == errno.ECONNREFUSED, "listener survived shutdown")


def app_help(fixture, app):
    result = fixture.run("noko-app --help", app, "--help")
    require(result.stdout == b"usage: noko-app [--help]\n" and result.stderr == b"", "app help streams")


def registered_workflow(fixture):
    payload = b"operation-check-literal"
    for name in ("report", "zz"):
        source = fixture.cwd / (name + ".json")
        data = json.dumps({"format": "noko-local-v1", "id": name, "entryStepId": "s",
                           "nodes": [{"id": "n", "kind": "literal", "text": payload.decode()}],
                           "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}).encode()
        source.write_bytes(data)
        registered = fixture.cli("workflow", "register", source.name, "--output", "json")
        expected = {"id": name, "workflow_id": name, "revision": 1, "digest": hashlib.sha256(data).hexdigest()}
        require(not registered.stderr and same(fixture.document(registered.stdout), expected), "workflow registration")
        exported = fixture.cli("workflow", "catalog", "export", name)
        require(exported.stdout == data and not exported.stderr, "workflow export bytes")

    source = fixture.cwd / "report.json"
    store = fixture.directory("report-store")
    args = ("--store", store, "--run-id", 41)
    ran = fixture.cli("workflow", "run", *args, source)
    view = fixture.document(ran.stdout)
    identity = lambda value: require(value["id"] == "41", "workflow.identity")
    control(identity, view, dict(view, id="42"), "workflow.identity")
    terminal = view.get("terminal") or {}
    require(not ran.stderr and re.fullmatch(r"[1-9][0-9]*", view["revision"])
            and terminal.get("cause") == "succeeded"
            and terminal.get("sink") == {"size": str(len(payload)), "hash": hashlib.sha256(payload).hexdigest()},
            "workflow terminal result reference")
    before = snapshot(store)
    require(bool(before), "workflow store was empty")
    result = fixture.cli("session", "result", "41", "--store", store)
    require(result.stdout == payload and not result.stderr, "workflow result bytes")
    for _ in range(2):
        status = fixture.cli("workflow", "status", *args)
        require(not status.stderr and same(fixture.document(status.stdout), view)
                and snapshot(store) == before, "reopened workflow changed state")
    fixture.capture(event="workflow.durable", id="41", revision=view["revision"],
                    source_sha256=hashlib.sha256(source.read_bytes()).hexdigest(),
                    files={str(path): hashlib.sha256(data).hexdigest() for path, data in sorted(before.items())})
    return source


def pixels(fixture, driver):
    result = fixture.run("app shell driver pixels", driver, "pixels", fixture.root)
    require(not result.stderr and result.stdout.endswith(b"\n"), "pixels driver streams")
    shots = [fixture.document(line) for line in result.stdout.splitlines()]
    expected = [("light", 1), ("light", 2), ("hundred", 1), ("again", 1),
                ("scrolled", 1), ("scrolled", 2), ("dark", 1)]
    require(same([(shot["shot"], shot["scale"]) for shot in shots], expected), "seven offscreen captures")
    for shot, (name, scale) in zip(shots, expected):
        what = f"{name} at scale {scale}"
        require(same((shot["width"], shot["height"]), (1380 * scale, 840 * scale)), what + " dimensions")
        if name == "dark":
            close_to(shot["canvas"], [0x14, 0x0f, 0x0c, 0xff], what + " canvas")
        else:
            close_to(shot["sidebar"], [0xff, 0xff, 0xff, 0xff], what + " sidebar")
            close_to(shot["canvas"], [0xf9, 0xf6, 0xf4, 0xff], what + " canvas")
        require(same(shot["row_targets"], 17), what + " row targets")
        require_drawn(shot, what, 17, 17)
        require(same(shot["bar_ink"], 0), what + " lower bar contains ink")
    hundred, again = shots[2:4]
    require(same((hundred["held_rows"], again["held_rows"]), (100, 256)), "pixel captures held 100 and 256 rows")
    require(same((hundred["commands"], hundred["labels"]), (again["commands"], again["labels"])),
            "100 and 256 rows had different offscreen drawing costs")


def row_probe(fixture, probe):
    result = fixture.run("app workflow title pixels", probe, fixture.root)
    require(not result.stderr and result.stdout.endswith(b"\n"), "workflow title probe streams")
    measurements = [fixture.document(line) for line in result.stdout.splitlines()]
    fields = {"changed", "restored", "control_changed", "control_restored", "repeated",
              "control_repeated", "unchanged", "blanked", "blanked_control"}
    require(len(measurements) == 2, "expected exactly two workflow title measurements")
    for scale, shot in enumerate(measurements, 1):
        require(set(shot) == fields | {"scale"} and same(shot["scale"], scale),
                "unexpected workflow title measurement fields or scale")
        width, height = 200 * scale, 36 * scale
        for key in fields:
            diff = shot[key]
            require(isinstance(diff, dict) and set(diff) == {"pixels", "scanlines"}
                    and all(type(value) is int for value in diff.values()), "malformed crop counts")
            rows, pixels_changed = diff["scanlines"], diff["pixels"]
            require(0 <= rows <= height and rows <= pixels_changed <= rows * width, "invalid crop counts")

        def visible(diff):
            return diff["pixels"] >= 2 and diff["scanlines"] >= 2

        require(visible(shot["changed"]) and visible(shot["restored"]), "workflow title did not change on multiple scanlines")
        require(all(shot[key]["pixels"] == 0 for key in
                    ("control_changed", "control_restored", "repeated", "control_repeated")),
                "neighbor changed or original workflow title did not return")
        require(not visible(shot["unchanged"]) and not visible(shot["blanked"])
                and shot["unchanged"]["pixels"] == shot["blanked"]["pixels"] == 0
                and shot["blanked_control"]["pixels"] > 0,
                "workflow title negative controls did not isolate title ink")
        counts = " ".join(f"{key}={shot[key]['pixels']}/{shot[key]['scanlines']}" for key in sorted(fields))
        print(f"  workflow title {scale}x pixels/scanlines {counts}", flush=True)


def offscreen(fixture, driver, probe):
    failures = []
    probe_fixture = Fixture(fixture.directory("title-probe"), fixture.binary, fixture.evidence)
    for check, target, binary in ((pixels, fixture, driver), (row_probe, probe_fixture, probe)):
        try:
            check(target, binary)
        except (ObservationError, AssertionError, ValueError, KeyError, TypeError) as error:
            failures.append(str(error) if isinstance(error, ObservationError) else "malformed pixel results")
    require(not failures, ", ".join(failures))


def workflow_pixels(fixture, probe):
    def observe(mode):
        run = fixture.run("app Workflows row pixels " + mode, probe, fixture.root, mode)
        require(not run.stderr and run.stdout.endswith(b"\n"), "workflow row probe streams")
        rows = [fixture.document(line) for line in run.stdout.splitlines()]
        require([row["scale"] for row in rows] == [1, 2], "workflow row probe scales")
        return rows

    def ink(diff):
        return diff["ink"]["pixels"] >= 2 and diff["ink"]["scanlines"] >= 2

    def check(row):
        scale = row["scale"]
        require(ink(row["ink"]), f"workflow.row.ink/{scale}x")
        require(row["suppressions"] == 0 and row["id"] == "report" and row["index"] == 0
                and type(row["key"]) is int and row["key"] > 0 and row["sequence"] == 1
                and row["clip"] == [224 * scale, 66 * scale, 400 * scale, 106 * scale]
                and all(count > 0 for count in row["counts"]), "workflow row identity or geometry")
        paired = [row[key] for key in ("ink", "changed", "changed_mask", "reference", "restored")]
        require(all(diff["outside"] == 0 and len(diff["mask"]) == 32
                    and all(type(value) is int and 0 <= value <= 255 for value in diff["mask"]) for diff in paired)
                and ink(row["changed"]) and ink(row["changed_mask"])
                and row["changed_mask"]["mask"] != row["ink"]["mask"]
                and row["ink"] == row["reference"] and row["restored"]["exact_inside"] == 0,
                "workflow row glyph paired capture")

    clean = observe("clean")
    for row in clean:
        check(row)
    for scale in (1, 2):
        faulty = observe(f"suppress-{scale}")
        for row, reference in zip(faulty, clean, strict=True):
            if row["scale"] != scale:
                check(row)
                require(row == reference, "row control changed the healthy scale")
                continue
            require(row["suppressions"] == 1 and row["ink"]["outside"] == 0
                    and row["ink"]["ink"] == {"pixels": 0, "scanlines": 0}
                    and all(row[field] == reference[field] for field in
                            ("key", "id", "index", "sequence", "clip", "counts", "reference", "changed_mask"))
                    and row["changed"]["outside"] == row["restored"]["outside"] == 0,
                    "row suppression escaped its label")
            control(check, reference, row, f"workflow.row.ink/{scale}x")
    require(observe("clean") == clean, "restored workflow captures changed")


def executable(path):
    if not path.is_absolute() or path.is_symlink() or not path.is_file() or not os.access(path, os.X_OK):
        raise ContainmentError("required executable is missing or is not an absolute regular executable")
    return path.resolve(strict=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("noko", "driver", "app", "probe", "run_dir"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    if not __debug__:
        raise ContainmentError("the PTY oracle requires Python assertions")
    os.umask(0o077)
    for name in ("ODIN_BUILD_ROOT", "RAVEN_BUILD_ROOT"):
        configured = Path(os.environ.get(name, ""))
        if (not configured.is_absolute() or configured.parts[1:2] == ("Volumes",)
                or ".builds" in configured.parts or configured.is_symlink()):
            raise ContainmentError(f"{name} must specify an internal root")
    binary = executable(args.noko)
    worker = executable(args.noko.with_name("noko-storage"))
    if binary != executable(noko()) or worker != binary.with_name("noko-storage"):
        raise ContainmentError("checked CLI and sibling storage worker do not match the selected mode")
    run_dir = args.run_dir.resolve(strict=True)
    if (not args.run_dir.is_absolute() or not run_dir.is_dir()
            or not run_dir.is_relative_to((ROOT / ".raven").resolve(strict=True))):
        raise ContainmentError("driver and app must be under the Raven run directory")
    driver, app, probe = map(executable, (args.driver, args.app, args.probe))
    if (driver, app, probe) != tuple(run_dir / name for name in ("driver", "noko-app", "row_probe")):
        raise ContainmentError("an offscreen executable is outside the selected Raven run")
    print(f"checked CLI: {binary}\nchecked storage worker: {worker}", flush=True)
    # Resolve the configured checkout build root while the runner's HOME is intact.
    paths = subprocess.run([sys.executable, "-IB", str(ROOT / "scripts/odin_paths.py")], cwd=ROOT,
                           stdin=subprocess.DEVNULL, capture_output=True, text=True, check=True, timeout=IO_LIMIT)
    preferred = Path(paths.stdout.strip()).resolve(strict=True)
    if not preferred.is_relative_to(Path(os.environ["ODIN_BUILD_ROOT"]).resolve(strict=True)):
        raise ContainmentError("checkout build root escaped the approved location")
    evidence = Path(tempfile.mkdtemp(prefix="operation.", dir=run_dir))
    print(f"operation evidence: {evidence}", flush=True)
    binaries = {}
    for path in (binary, worker, driver, app, probe):
        with path.open("rb") as source:
            binaries[path.name] = hashlib.file_digest(source, "sha256").hexdigest()
    (evidence / "executables.json").write_text(json.dumps(binaries, sort_keys=True) + "\n")

    with owned_scratch(preferred) as shared:
        linked = Fixture(shared, binary, evidence / "06.jsonl")
        source = None

        def register(_fixture):
            nonlocal source
            source = registered_workflow(linked)

        def servers(fixture):
            console(fixture)
            require(source is not None, "linked workflow registration is missing")
            linked.evidence = fixture.evidence
            console(linked, source)

        def frames(fixture):
            offscreen(fixture, driver, probe)
            require(source is not None, "linked workflow registration is missing")
            linked.evidence = fixture.evidence
            workflow_pixels(linked, probe)

        cases = (
            ("private scratch fallback", fallback),
            ("gmail signed out", gmail),
            ("gdocs signed out", lambda fixture: google_read(fixture, ("gdocs", "about", "get"), "drive:reader")),
            ("calendar signed out", lambda fixture: google_read(fixture, ("calendar", "calendars"), "calendar:reader")),
            ("notion signed out", notion),
            ("workflow registration and execution", register),
            ("workflow resume and continue", resume_and_continue),
            ("workflow cancel and reopen", cancel_and_reopen),
            ("terminal PTY", terminal),
            ("loopback web console", servers),
            ("app help", lambda fixture: app_help(fixture, app)),
            ("app offscreen pixels", frames),
        )
        return run_cases(preferred, binary, evidence, cases)


def run_cases(preferred, binary, evidence, cases):
    passed = failed = 0
    results = []
    for index, (name, case) in enumerate(cases, 1):
        print(f"case {name}", flush=True)
        try:
            with owned_scratch(preferred) as leaf:
                fixture = Fixture(leaf, binary, evidence / f"{index:02}.jsonl", readonly=2 <= index <= 5)
                fixture.capture(event="case", name=name)
                case(fixture)
        except ContainmentError as error:
            print(f"FAIL {name}: {error}", flush=True)
            results.append({"case": name, "status": "failed", "diagnostic": str(error)})
            failed += 1
            break
        except ObservationError as error:
            print(f"FAIL {name}: {error}", flush=True)
            results.append({"case": name, "status": "failed", "diagnostic": str(error)})
            failed += 1
        except Exception as error:
            # External payloads and raw terminal data may be embedded in other exceptions.
            frame = error.__traceback__
            while frame.tb_next is not None:
                frame = frame.tb_next
            filename = Path(frame.tb_frame.f_code.co_filename).name
            diagnostic = f"{type(error).__name__} at {filename}:{frame.tb_lineno}"
            print(f"FAIL {name}: {diagnostic}", flush=True)
            results.append({"case": name, "status": "failed", "diagnostic": diagnostic})
            failed += 1
        else:
            print(f"PASS {name}", flush=True)
            results.append({"case": name, "status": "passed"})
            passed += 1
    unrun = len(cases) - passed - failed
    results.extend({"case": name, "status": "not run"} for name, _ in cases[len(results):])
    (evidence / "cases.json").write_text(json.dumps(results, indent=2) + "\n")
    print(f"operation check: {passed} passed, {failed} failed, {unrun} not run", flush=True)
    return 1 if failed or unrun else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except ContainmentError as error:
        sys.exit(f"operation check containment: {error}")
