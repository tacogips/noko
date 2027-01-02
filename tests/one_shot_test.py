#!/usr/bin/env python3
"""Controls of tests/one_shot.py with synthetic children. No noko, no network
beyond the loopback socket of a child. Every verdict is a call, not an assert,
so `python -O` removes none."""
import os
import socket
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import one_shot  # noqa: E402

ENV = {"PATH": "/usr/bin:/bin"}
FLOOD = 1 << 20
# Each child reads the secret first, as a host does.
HEAD = "import socket, sys, time\nsys.stdin.readline()\n"
ANNOUNCE = "print('http://127.0.0.1:%d/graphql' % port, flush=True)\n"
# More on stderr than a pipe holds, before the reply.
SERVE = HEAD + f"""server = socket.socket()
server.bind(('127.0.0.1', 0))
server.listen(1)
server.settimeout(20)
port = server.getsockname()[1]
""" + ANNOUNCE + f"""connection, _ = server.accept()
connection.recv(65536)
sys.stderr.write('e' * {FLOOD})
sys.stderr.flush()
connection.sendall(b'HTTP/1.1 200 OK\\r\\nContent-Length: 11\\r\\n\\r\\n{{"data":{{}}}}')
connection.close()
"""
STALL = HEAD + "sys.stdout.write('http://127')\nsys.stdout.flush()\ntime.sleep(60)\n"
BAD_PORT = HEAD + "print('http://127.0.0.1:70000/graphql', flush=True)\ntime.sleep(60)\n"
# A port that was free and has no listener.
REFUSED = HEAD + """server = socket.socket()
server.bind(('127.0.0.1', 0))
port = server.getsockname()[1]
server.close()
""" + ANNOUNCE + "time.sleep(60)\n"
# Both read the bearer and write it back: one on stderr before an exchange that
# never ends, one as its announcement.
ECHO_HEAD = "import socket, sys, time\nsecret = sys.stdin.readline().strip()\n"
ECHO_HUNG = ECHO_HEAD + """sys.stderr.write('refused ' + secret)
sys.stderr.flush()
server = socket.socket()
server.bind(('127.0.0.1', 0))
server.listen(1)
port = server.getsockname()[1]
""" + "print('http://127.0.0.1:%d/graphql' % port, flush=True)\ntime.sleep(60)\n"
ECHO_ANNOUNCE = ECHO_HEAD + "print('http://bad/' + secret, flush=True)\ntime.sleep(60)\n"
HUNG = HEAD + """server = socket.socket()
server.bind(('127.0.0.1', 0))
server.listen(1)
port = server.getsockname()[1]
""" + ANNOUNCE + "time.sleep(60)\n"


def require(condition, what):
    if not condition:
        raise AssertionError(what)


def launch(script, **options):
    return one_shot.Host([sys.executable, "-B", "-c", script], ENV, "/", **options)


def collected(process):
    require(process.poll() is not None, "a child was not collected")
    for stream in (process.stdin, process.stdout, process.stderr):
        require(stream is None or stream.closed, "a pipe stayed open")


def complete_reply():
    host = launch(SERVE)
    answer = host.send("{}", seconds=20.0)
    require(answer.failure is None and not answer.echoed, answer.failure)
    require((answer.status, answer.text) == (200, '{"data":{}}'), answer[:2])
    require(answer.output.count("e") >= FLOOD, len(answer.output))
    collected(host.proc)


def concurrent_output_budget():
    before, tail = SERVE.split("sys.stderr.write", 1)
    _, reply = tail.split("connection.sendall", 1)
    serve = before.replace(HEAD, ECHO_HEAD)
    reply = "connection.sendall" + reply
    exact = f"sys.stdout.write('o' * {FLOOD}); sys.stderr.write('e' * {FLOOD})\n"
    hosts = []
    try:
        hosts.append(launch(serve + exact + reply))
        for stream in ("stdout", "stderr"):
            # The limit lands in the middle of the bearer. Neither pipe of
            # this child may be published, even if truncation hides the echo.
            output = (f"sys.{stream}.write('x' * ({FLOOD} - 32) + secret)\n"
                      "sys.stdout.write('out'); sys.stderr.write('err')\n")
            hosts.append(launch(serve + output + reply))
        for index, (host, trip) in enumerate(zip(hosts, one_shot.race(hosts, "{}"))):
            require((trip.status, trip.body, trip.code) == (200, '{"data":{}}', 0), "reply or exit lost")
            cached = one_shot.owned.collected(host.proc)
            if index == 0:
                require(trip.failure is None and not host.echoed, trip.failure)
                require((trip.out, trip.err) == ("o" * FLOOD, "e" * FLOOD), "exact output changed")
                require((cached.out, cached.err) == (b"o" * FLOOD, b"e" * FLOOD), "exact cache changed")
            else:
                stream = ("stdout", "stderr")[index - 1]
                error = f"{stream} exceeded {FLOOD} bytes"
                require(trip.failure == f"cleanup failed: {[error]}", "overflow was not rejected")
                require(not trip.out and not trip.err and not cached.out and not cached.err, "output escaped")
                require(host.token[:32] not in repr((trip, cached)), "a bearer prefix escaped")
            require(host.proc.returncode == 0, "child died before it drained")
            collected(host.proc)
            with socket.socket() as probe:
                probe.settimeout(1)
                try:
                    probe.connect(("127.0.0.1", host.port))
                except ConnectionRefusedError:
                    pass
                else:
                    raise AssertionError("the listener stayed open")
            host.close()
            host.close()
            require(one_shot.owned.collected(host.proc) is cached, "repeat close changed the cached result")
    finally:
        for host in hosts:
            host.close()


def announcements():
    for script, seconds in ((STALL, 2.0), (BAD_PORT, 20.0)):
        host = launch(script, seconds=seconds)
        require(host.port is None and host.failure, script)
        collected(host.proc)
        answer = host.send("{}")
        require(answer.failure and answer.status is None and not answer.echoed, answer)


def broken_exchanges():
    for script in (REFUSED, HUNG):
        host = launch(script)
        answer = host.send("{}", seconds=2.0)
        require(answer.failure and not answer.echoed, script)
        collected(host.proc)


def echoes():
    """A bearer on stderr of a failed exchange, and in an invalid announcement,
    is found and reaches no field that a caller could print."""
    for script in (ECHO_HUNG, ECHO_ANNOUNCE):
        host = launch(script)
        answer = host.send("{}", seconds=2.0)
        require(answer.echoed and answer.failure, script)
        shown = repr((answer, host.line, host.failure, host.left))
        require(host.token not in shown and host.token[:32] not in shown, "the bearer can still be printed")
        collected(host.proc)


def second_launch():
    held = launch(HUNG)

    def refuse(*_args, **_options):
        raise OSError("synthetic launch failure")

    try:
        launch(HUNG, popen=refuse)
    except OSError:
        pass
    else:
        raise AssertionError("the failed launch did not raise")
    require(held.proc.poll() is None, "the held host ended early")
    one_shot.close_all()
    collected(held.proc)


def misuses():
    code, out, _ = one_shot.misuse([sys.executable, "-B", "-c", "raise SystemExit(2)"], ENV, "/")
    require((code, out) == (2, b""), (code, out))
    # It reads stdin, which never ends.
    flood = f"import sys\nsys.stderr.write('e' * {FLOOD})\nsys.stdin.readline()\n"
    code, _, err = one_shot.misuse([sys.executable, "-B", "-c", flood], ENV, "/", seconds=3.0)
    require(code is None and len(err) == FLOOD, (code, len(err)))


def main():
    os.chdir("/")
    started = time.monotonic()
    for control in (complete_reply, concurrent_output_budget, announcements, broken_exchanges, echoes,
                    second_launch, misuses):
        control()
        print(f"{control.__name__} ok", flush=True)
    require(time.monotonic() - started < 120, "a control was not bounded")
    require(all(host.collected for host in one_shot.HOSTS), "a host was not collected")


if __name__ == "__main__":
    main()
