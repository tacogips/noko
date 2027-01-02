"""SVC-S32 controls. Run outside the product case and assertion counters."""

import errno
import os
import socket
import subprocess
import sys
import threading
from contextlib import ExitStack, contextmanager
from types import SimpleNamespace
from unittest.mock import patch


BIN_CASES = (
    "usage-and-help", "registrations-offline", "registration-stall-cancel", "bind-and-announce",
    "lifecycle", "r5-source-collision", "quotas", "canonical-vectors", "rejected-inputs",
    "accepted-framing-variants", "surplus-truncation-and-skew", "deadline-and-stalls", "cancellation",
    "queued-peer-release", "two-owners-race",
)
INVENTORY = tuple((name, "bin") for name in BIN_CASES) + (("fault-injection", "fault"),)
WAIT_STDIN = "import sys; sys.stdin.buffer.read()"
BLOCKED = "import threading; threading.Event().wait(60)"


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def expect_error(call, error_type, verify):
    try:
        call()
    except error_type as error:
        verify(error)
    else:
        raise RuntimeError(f"expected {error_type.__name__}")


def exact(expected):
    def verify(error):
        require(error is expected, f"original exception was replaced: {error!r}")
    return verify


@contextmanager
def capture(h):
    """Keep independent references even if the harness drops its registry entries."""
    processes, sockets = [], []
    popen, make_socket = subprocess.Popen, socket.socket

    def start(*args, **kwargs):
        child = popen(*args, **kwargs)
        processes.append((child, tuple(f for f in (child.stdin, child.stdout, child.stderr) if f is not None)))
        return child

    def make(*args, **kwargs):
        sock = make_socket(*args, **kwargs)
        sockets.append(sock)
        return sock

    try:
        socket_api = SimpleNamespace(**(vars(socket) | {"socket": make}))
        with patch.object(subprocess, "Popen", side_effect=start), patch.object(h, "socket", socket_api):
            yield processes, sockets
    finally:
        # Independent test fallback also works when checking the original helpers.
        try:
            h.cleanup()
        finally:
            with ExitStack() as cleanup:
                for sock in sockets:
                    cleanup.callback(sock.close)
                for child, streams in processes:
                    for stream in streams:
                        cleanup.callback(stream.close)
                    cleanup.callback(reap, child)


def reap(child):
    if child.poll() is None:
        child.kill()
        child.wait(timeout=10)


def closed(h, processes=(), sockets=()):
    require(all(child.returncode is not None and all(stream.closed for stream in streams)
                for child, streams in processes), "child still running or a parent pipe remains open")
    require(all(sock.fileno() == -1 for sock in sockets), "socket descriptor remains open")
    require(not h.LIVE and not h.SOCKS,
            f"completed objects remain registered: children={len(h.LIVE)}, sockets={len(h.SOCKS)}")


def helper(h, source):
    fx = SimpleNamespace(binary=sys.executable, root=h.WORK, dir=h.WORK, reg_bytes=lambda: b"registration")
    it = h.Intake(fx)
    it.argv = lambda: [sys.executable, "-B", "-c", source]
    return it


def successful_operations(h):
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
        listener.bind((h.HOST, 0))
        listener.listen(1)
        listener.settimeout(5)
        port = listener.getsockname()[1]
        ready = threading.Event()
        errors = []

        def peer():
            try:
                ready.set()
                for _ in range(3):
                    conn, _ = listener.accept()
                    with conn:
                        conn.settimeout(5)
                        require(conn.recv(1) == b"x", "lifetime peer received the wrong byte")
                        conn.sendall(b"y")
            except BaseException as error:
                errors.append(error)

        worker = threading.Thread(target=peer, name="lifetime-loopback")
        worker.start()
        try:
            require(ready.wait(5), "lifetime peer did not start")
            with capture(h) as (processes, sockets):
                residues = []
                for _ in range(3):
                    require(h.cli("/usr/bin/true") == (0, b"", b""), "lifetime CLI result changed")
                    residues.append((len(h.LIVE), len(h.SOCKS)))
                    require(h.exchange(port, b"x", timeout=5) == b"y", "lifetime exchange result changed")
                    residues.append((len(h.LIVE), len(h.SOCKS)))
                worker.join(5)
                require(not worker.is_alive() and not errors, f"lifetime peer did not finish cleanly: {errors!r}")
                require(all(child.returncode == 0 and all(stream.closed for stream in streams)
                            for child, streams in processes), "successful CLI still owns a process or pipe")
                require(all(sock.fileno() == -1 for sock in sockets), "successful exchange still owns a descriptor")
                require(residues == [(0, 0)] * 6, f"operation-boundary registry counts: {residues}")
                closed(h, processes, sockets)
                it = helper(h, WAIT_STDIN)
                it.start(read=False, hold_stdin=True)
                child = it.p
                with patch.object(child, "kill", wraps=child.kill) as kill:
                    require(it.finish().code == 0, "held-stdin helper failed")
                    require(it.p is None, "finished Intake still retains its child")
                    it.finish()
                    it.close()
                    it.close()
                    kill.assert_not_called()
                closed(h, processes, sockets)
        finally:
            listener.close()
            worker.join(6)
            require(not worker.is_alive(), "lifetime peer survived teardown")


def failed_operations(h):
    marker = OSError(errno.EIO, "injected fixture setup failure")
    with capture(h) as (processes, sockets):
        with patch.object(socket.socket, "connect", side_effect=marker):
            expect_error(lambda: h.open_client(1), OSError, exact(marker))
        require(len(sockets) == 1, "connect failure did not acquire a socket")
        closed(h, sockets=sockets)

        it = helper(h, BLOCKED)
        with patch.object(it.fx, "reg_bytes", side_effect=marker):
            expect_error(it.start, OSError, exact(marker))
        require(it.p is None and len(processes) == 1, "failed registration setup retained its child")
        closed(h, processes)

        it = helper(h, "print('malformed announcement', flush=True); " + BLOCKED)
        expect_error(it.start, h.Abort,
                     lambda error: require("malformed announcement" in str(error), "bad announcement was lost"))
        require(it.p is None and len(processes) == 2, "malformed announcement retained its child")
        closed(h, processes)

        it = helper(h, BLOCKED)
        it.start(read=False, hold_stdin=True)
        timeout = subprocess.TimeoutExpired(it.argv(), 0)
        with patch.object(it.p, "communicate", side_effect=timeout):
            expect_error(it.finish, h.Abort,
                         lambda error: require(error.__cause__ is timeout, "communication timeout lost its cause"))
        require(it.p is None and len(processes) == 3, "failed finish retained its child")
        closed(h, processes)

        it = helper(h, BLOCKED)
        it.start(read=False, hold_stdin=True)
        child, streams = processes[-1]
        primary = RuntimeError("original fixture failure")

        def fail_with_wait_error():
            with h.retiring(it.close):
                raise primary

        with patch.object(child, "wait", side_effect=marker) as wait:
            expect_error(fail_with_wait_error, RuntimeError, exact(primary))
            wait.assert_called_once_with(timeout=10)
        require(any("injected fixture setup failure" in note for note in primary.__notes__),
                "secondary wait failure was lost")
        require(child in h.LIVE and it.p is child and all(stream.closed for stream in streams),
                "failed wait lost ownership or skipped a pipe")
        it.close()
        closed(h, processes)


def queued_failure(h, binary):
    marker = OSError(errno.EIO, "injected second queued client refusal")
    pipe_fds = []
    open_client = h.open_client
    pipe = os.pipe
    calls = 0

    def new_pipe():
        pair = pipe()
        pipe_fds.extend(pair)
        return pair

    def client(port):
        nonlocal calls
        calls += 1
        if calls == 2:
            raise marker
        return open_client(port)

    with capture(h) as (processes, sockets):
        os_api = SimpleNamespace(**(vars(os) | {"pipe": new_pipe}))
        with patch.object(h, "os", os_api), patch.object(h, "open_client", side_effect=client):
            try:
                expect_error(lambda: h.queued_peer_release(binary, "lifetime"), OSError, exact(marker))
                require(calls == 2 and len(pipe_fds) == 2 and len(sockets) == 1 and len(processes) == 2,
                        "queued control did not reach partial client setup")
                for fd in pipe_fds:
                    expect_error(lambda: os.fstat(fd), OSError,
                                 lambda error: require(error.errno == errno.EBADF, f"unexpected fd error {error!r}"))
                closed(h, processes, sockets)
            finally:
                for fd in pipe_fds:
                    try:
                        os.close(fd)
                    except OSError as error:
                        if error.errno != errno.EBADF:
                            raise


def race_failures(h, binary):
    fx = h.Fixture(binary, "race-lifetime", h.SVIX).init()
    sp = fx.spec(fx.default_body())
    start = threading.Thread.start
    workers = []
    marker = RuntimeError("injected second race start refusal")

    def start_second_refused(worker):
        if workers:
            raise marker
        start(worker)
        workers.append(worker)

    with capture(h) as (processes, sockets):
        with patch.object(threading.Thread, "start", start_second_refused):
            expect_error(lambda: h.race(fx, [sp, sp], binary), RuntimeError, exact(marker))
        require(len(workers) == 1 and not workers[0].is_alive() and not h.RACE_CLIENTS,
                "first race client survived partial launch")
        require(len(processes) == 2, "partial race control did not acquire both owners")
        closed(h, processes, sockets)

    marker = RuntimeError("injected first race join failure")
    join = threading.Thread.join
    joins = []

    def fail_first_join(worker, timeout):
        joins.append(worker)
        if len(joins) == 1:
            raise marker
        join(worker, timeout)

    with capture(h) as (processes, sockets):
        with patch.object(threading.Thread, "join", fail_first_join):
            expect_error(lambda: h.race(fx, [sp, sp], binary), RuntimeError, exact(marker))
        require(len(set(joins)) == 2 and all(not worker.is_alive() for worker in joins) and not h.RACE_CLIENTS,
                "a failed join prevented the harness from collecting both race clients")
        closed(h, processes, sockets)

    message = "injected race client read failure"
    readers = threading.Barrier(2, timeout=5)

    def fail_read(*_):
        readers.wait()
        raise RuntimeError(message)

    def report(error):
        require(len(error.exceptions) == 2 and all(str(member) == message for member in error.exceptions),
                f"race client error was lost: {error!r}")

    with capture(h) as (processes, sockets):
        with patch.object(h, "read_all", side_effect=fail_read) as read:
            expect_error(lambda: h.race(fx, [sp, sp], binary), BaseExceptionGroup, report)
        require(read.call_count == 2 and len(processes) == 2 and len(sockets) == 2 and not h.RACE_CLIENTS,
                "client failure control did not join both clients after opening their sockets")
        closed(h, processes, sockets)


def fallback(h):
    with capture(h) as (_, sockets):
        sock = h.track_socket(h.socket.socket(socket.AF_INET, socket.SOCK_STREAM))
        require(sock.fileno() >= 0, "fallback control did not acquire an open socket")
        expect_error(lambda: h.end_case("lifetime-fallback", "control"), h.Abort,
                     lambda error: require("fixture residue after" in str(error), "fallback missed the residue"))
        closed(h, sockets=sockets)
        h.cleanup()
        closed(h, sockets=sockets)


def run(h, binary):
    require(tuple((name, kind) for name, kind, _ in h.CASES) == INVENTORY, "process case inventory changed")
    for control, args in (
        (successful_operations, ()), (failed_operations, ()), (queued_failure, (binary,)),
        (race_failures, (binary,)), (fallback, ()),
    ):
        h.begin_case()
        control(h, *args)
        h.begin_case()
        print(f"ok lifetime control {control.__name__}", flush=True)
