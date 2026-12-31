"""Exercise the shipped quota-only serve path with private synthetic inputs.

Usage: python -B tests/quotaquery/service.py PRIVATE_WORK NOKO CATALOG_FIXTURE
All processes are owned and reaped here. Sockets connect only to local test
listeners. Run on Darwin with PRIVATE_WORK under securely owned ancestors.
"""

from contextlib import contextmanager
import http.client
import importlib.util
import json
import os
from pathlib import Path
import re
import select
import signal
import socket
import struct
import subprocess
import sys
import time

REPO = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("serve_test", REPO / "tests/graphql_web_host/cli.py")
host = importlib.util.module_from_spec(spec)
spec.loader.exec_module(host)

FIELD = 'subscriptionUsage(profile:"blue",vendor:"muse-acp",source:"allowance")'
QUERY = "{ " + FIELD + " }"
POLL = json.dumps({"query": QUERY}, separators=(",", ":")).encode()
ENV_GRANTS = (
    "NOKO_WEB_INSTANCE_WRITES", "NOKO_WEB_INSTANCE_DEFINITION", "NOKO_WEB_INSTANCE_RUNS",
    "NOKO_WORKERS_PROFILE", "NOKO_WORKERS_WRITE_PROFILE", "NOKO_SETTINGS_PROFILE",
    "NOKO_SETTINGS_WRITE_PROFILE", "NOKO_DEVICE_AUTH_ROOT",
)
BRIDGE_PREFIX = r"""#!/bin/sh
[ "$#" -eq 3 ] && [ "$1" = quota-read ] && [ "$2" = muse ] && [ "$3" = allowance ] || exit 99
[ "$HOME" = "$PWD" ] && [ "$PATH" = /usr/bin:/bin ] && [ "${XDG_STATE_HOME+x}" = "" ] || exit 98
if IFS= read -r forbidden || [ -n "$forbidden" ]; then exit 97; fi
printf '%s\n' "$$" >> launches || exit 96
printf '%s\n' 'PRIVATE_BRIDGE_STDERR_CANARY' >&2
if [ -f stall ]; then exec /bin/sleep 60; fi
if [ -f malformed ]; then
    printf '%s\n' '{"allowance":{"window":{"usedPercent":40},"weekly":{"usedPercent":-1}}}'
    exit 0
fi
"""
BRIDGE_REPLY = r"""printf '%s\n' '{"allowance":{"fiveHour":{"usedPercent":40},"weekly":{"usedPercent":75}}}'
"""


def fixture(work, binary, catalog_fixture, active, *, reply=BRIDGE_REPLY):
    world = host.World(work, binary, "quota-serve")
    root = host.private_dir(world.base / "catalog")
    result = catalog(catalog_fixture, world, "init", root, active)
    revision, generation, selected = result.split()
    assert selected == ("default" if active == "legacy" else active)
    cwd = host.private_dir(world.base / "bridge-cwd")
    executable = host.private_file(world.base / "bridge", BRIDGE_PREFIX + reply, mode=0o700)
    return world, root, revision, generation, cwd, executable


def catalog(executable, world, op, root, active):
    done = subprocess.run([executable, op, root, active], stdin=subprocess.DEVNULL,
                          capture_output=True, timeout=8, env=world.env, cwd=world.base)
    assert done.returncode == 0 and not done.stderr, (op, done.returncode, done.stderr)
    return done.stdout.decode()


def frame(root, revision, generation, cwd, executable, audience="local", expiry=None):
    expiry = clock_ms() + 30_000 if expiry is None else expiry
    return (f"noko-quota-1\tserve\t{audience}\t{root}\t{revision}\t1\n"
            f"blue\t{generation}\tmuse-acp\tallowance\t23\t{expiry}\t"
            f"{executable}\t{cwd}\t{cwd}\n").encode()


def clock_ms():
    return time.clock_gettime_ns(time.CLOCK_MONOTONIC) // 1_000_000


@contextmanager
def inherited_pipe(data=None):
    read, write = os.pipe()
    try:
        if data is not None:
            assert os.write(write, data) == len(data)
            os.close(write)
            write = None
        yield read
    finally:
        os.close(read)
        if write is not None:
            os.close(write)


def launch_args(root, fd, port=0):
    return ["--profile", "local", "--profile-dir", str(root), f"--graphql-quota-fd={fd}", "--port", str(port)]


class Server(host.Server):
    def __init__(self, world, root, data):
        self.bridge_cwd = world.base / "bridge-cwd"
        with inherited_pipe(data) as fd:
            self.process = subprocess.Popen(
                [world.binary, "serve", *launch_args(root, fd)],
                env=world.env, cwd=world.base, stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, pass_fds=(fd,),
            )
        try:
            ready, _, _ = select.select([self.process.stdout], [], [], 8)
            assert ready, "quota readiness timed out"
            line = self.process.stdout.readline()
            match = re.fullmatch(rb"http://127\.0\.0\.1:([1-9][0-9]*)\n", line)
            assert match, f"invalid readiness: {line!r}"
            self.port = int(match[1])
            self.token = json.loads(world.record.read_bytes())["probe_token"]
        except BaseException:
            self.kill()
            raise

    def kill(self):
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.communicate(timeout=8)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=5)
                # Failure recovery still owns a stalled synthetic process.
                for pid in launches(self.bridge_cwd):
                    try:
                        if os.getpgid(pid) == pid:
                            os.killpg(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                raise AssertionError("quota host failed to join after termination")
        super().kill()

    def get(self, path):
        client = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        try:
            client.request("GET", path)
            response = client.getresponse()
            assert response.status == 200
            return json.loads(response.read())
        finally:
            client.close()

    def connect_poll(self):
        headers = self.headers() + [f"Content-Length: {len(POLL)}"]
        payload = "\r\n".join(["POST /graphql HTTP/1.1", *headers, "", ""]).encode() + POLL
        conn = socket.create_connection(("127.0.0.1", self.port), timeout=5)
        try:
            conn.sendall(payload)
        except BaseException:
            conn.close()
            raise
        return conn


def launches(cwd):
    path = cwd / "launches"
    return [int(line) for line in path.read_text().splitlines()] if path.exists() else []


def wait_launch(cwd, count):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        pids = launches(cwd)
        if len(pids) == count:
            return pids[-1]
        time.sleep(0.01)
    raise AssertionError("expected one more bridge launch")


def gone(pid):
    for identity in (pid, -pid):
        try:
            os.kill(identity, 0)
        except ProcessLookupError:
            continue
        raise AssertionError(f"bridge process or group {identity} survived handoff")


def refusal(world, args, exit_code, fd=(), extra_env=None):
    result = subprocess.run(
        [world.binary, "serve", *args], pass_fds=fd, stdin=subprocess.DEVNULL, capture_output=True,
        cwd=world.base, env={**world.env, **(extra_env or {})}, timeout=8,
    )
    assert result.returncode == exit_code and not result.stdout, (args, result.returncode, result.stdout)
    assert result.stderr.startswith(b"noko serve: error: ") and result.stderr.count(b"\n") == 1
    assert not world.record.exists(), "refused startup published discovery"
    assert str(world.base).encode() not in result.stderr


def startup(world, catalog_data):
    root, _, _, cwd, _ = catalog_data
    safe = ("--help", "--quota")
    help_reply = world.run("serve", *safe, timeout=5)
    assert help_reply.returncode == 0 and not help_reply.stderr
    assert help_reply.stdout.startswith(b"Usage: noko serve --profile SERVICE")
    for word in (b"--graphql-quota-fd", b"partition", b"delegated", b"environment"):
        assert word in help_reply.stdout
    for tail in (["-h", "--quota"], [*safe, "--port", "0"], [*safe, "--quota"], ["--quota", "--help"]):
        refusal(world, tail, 2)

    read, write = os.pipe()
    os.close(read)
    try:
        broken = subprocess.run(
            [world.binary, "serve", *safe], cwd=world.base, env=world.env,
            stdout=write, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=5,
        )
        assert broken.returncode == 1
        assert broken.stderr == b"noko serve: error: writing the result failed\n"
    finally:
        os.close(write)

    # The writer remains open and idle. Every refusal must be a usage error.
    with inherited_pipe() as fd:
        args = launch_args(root, fd)
        refusal(world, args[2:], 2, (fd,))
        for extra in ("--graphql-public", "--graphql-write", "--graphql-console", "--store=/ignored",
                      "--scope=user", "--auth-root=/ignored", "--editor-root=/ignored",
                      "--graphql-catalog=/ignored", "--graphql-runs=/ignored",
                      "--profile=local", "--profile-dir=/ignored", "--port=0",
                      "--host=127.0.0.2", f"--graphql-quota-fd={fd}", "--help"):
            refusal(world, [extra, *args], 2, (fd,))
        for name in ENV_GRANTS:
            for value in ("", "canary"):
                refusal(world, args, 2, (fd,), {name: value})
    assert not world.state.exists(), "help or parsing touched the private state"

    for data in (b"broken\n", frame(*catalog_data, audience="different")):
        with inherited_pipe(data) as fd:
            refusal(world, launch_args(root, fd), 1, (fd,))

    # Startup must release the opened quota context on failed bind.
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as blocker:
        blocker.bind(("127.0.0.1", 0))
        blocker.listen()
        port = blocker.getsockname()[1]
        with inherited_pipe(frame(*catalog_data)) as fd:
            refusal(world, launch_args(root, fd, port), 1, (fd,))

    assert not launches(cwd), "startup attempted acquisition"


def expected_reply(received):
    # Written independently in wire order. Only the receipt time varies.
    return {
        "data": {"subscriptionUsage": {
            "vendor": "muse-acp", "status": "available",
            "sample": {
                "route": "muse", "source": "allowance", "observed_ms": received, "received_ms": received,
                "freshness": "fresh", "any_limit_hit": False, "earliest_reset_ms": None,
                "windows": [
                    {"name": "five_hour", "duration_seconds": 18000, "used_percent": 40000000,
                     "remaining_percent": 60000000, "hit": False, "reset_ms": None, "expired": None},
                    {"name": "seven_day", "duration_seconds": 604800, "used_percent": 75000000,
                     "remaining_percent": 25000000, "hit": False, "reset_ms": None, "expired": None},
                ],
                "credits": None,
            },
            "headroom": {"remaining_numerator": 25000000, "remaining_denominator": 100000000,
                         "rate_limited": False, "reset_ms": None},
        }},
    }


def no_sample(reply, reason=None):
    assert reply.get("data") is None and len(reply.get("errors", [])) == 1, reply
    if reason is not None:
        assert reply["errors"] == [{
            "message": "Subscription quota query failed",
            "extensions": {"code": "RESOLVER", "reason": reason},
        }], reply


def unsuccessful_requests(server, boot, cwd):
    base = server.headers()
    host.refused(server.post(POLL, server.headers(bearer=False)), 401, "invalid_bearer")
    host.refused(server.post(POLL, [*base[:2], "Authorization: Bearer " + "0" * 64]), 401, "invalid_bearer")
    host.refused(server.post(POLL, ["Host: invalid.example", *base[1:]]), 403, "invalid_host")
    host.refused(server.post(POLL, [
        *base, f"Origin: http://127.0.0.1:{server.port}", "X-Noko-CSRF: " + boot["csrfToken"],
        "X-Noko-Profile: blue",
    ]), 403, "invalid_profile")
    host.refused(server.post(POLL, target="/%67raphql"), 400, "invalid_path")
    host.refused(server.raw([*base, "Expect: 100-continue", "Content-Length: 32769"]), 413, "body_too_large")
    status, _, bad = server.post(b"{")
    assert status == 200
    no_sample(json.loads(bad))
    for document in (
        "{ webProbe { port } }", "{ configuration { revision } }", "{ __schema { types { name } } }",
        "{ x:" + FIELD + " }", "{ " + FIELD + " " + FIELD + " }",
        "{ " + FIELD + " @skip(if:true) }", "{ " + FIELD + " @include(if:false) }",
        "{ " + FIELD + " { vendor } }", "mutation { " + FIELD + " }",
        "{ " + FIELD[:-1] + ',executable:"/private/forbidden") }',
        "{ " + FIELD.replace('"blue"', "42") + " }",
    ):
        no_sample(server.query(document))
    no_sample(server.query("query Q($p:String!) { " + FIELD.replace('"blue"', "$p") + " }", {"p": 7}))
    for subject in ("default", "local"):
        no_sample(server.query(QUERY.replace('"blue"', f'"{subject}"')), "denied")
    multiple = json.dumps({
        "query": "query Selected { " + FIELD + " @skip(if:true) } query Other " + QUERY,
        "operationName": "Selected",
    }).encode()
    status, _, rejected = server.post(multiple)
    assert status == 200
    no_sample(json.loads(rejected))
    no_sample(server.query(QUERY.replace('"blue"', '"../blue"')), "binding")
    no_sample(server.query(QUERY.replace('"muse-acp"', '"openai"')), "unsupported")
    no_sample(server.query("{ " + FIELD[:-1] + ',protocolVersion:"2.0") }'), "unsupported")
    assert not launches(cwd), "refused request started a bridge"


def check_values(server, cwd):
    variable = "query Q($p:String!) { " + FIELD.replace('"blue"', "$p") + " }"
    typed = json.dumps({"query": variable, "variables": {"p": "blue"}}).encode()
    for i, body in enumerate((POLL, typed), 1):
        before = time.time_ns() // 1_000_000
        status, _, reply = server.post(body, finish=(i == 1))
        after = time.time_ns() // 1_000_000
        assert status == 200
        received = json.loads(reply)["data"]["subscriptionUsage"]["sample"]["received_ms"]
        assert before <= received <= after
        assert reply == json.dumps(expected_reply(received), separators=(",", ":")).encode()
        assert len(launches(cwd)) == i
        gone(launches(cwd)[-1])

    bad = host.private_file(cwd / "malformed", b"")
    try:
        no_sample(server.query(QUERY), "malformed")
        assert len(launches(cwd)) == 3
        gone(launches(cwd)[-1])
    finally:
        bad.unlink()


def bootstrap(server, profile, desired=False):
    boot = server.get("/api/v1/bootstrap")
    expected = {
        "boundPort": server.port, "configuredPort": 43987 if desired else server.port,
        "isEnabled": not desired, "restartRequired": desired,
        "revision": boot["revision"] if desired else 0, "state": "running",
    }
    assert boot["profile"] == profile and boot["server"] == expected, boot
    assert (boot["revision"] > 0 if desired else boot["revision"] == 0)
    return boot


def cancellation(work, binary, fixture_binary, mode):
    world, *data = fixture(work, binary, fixture_binary, "legacy")
    root, _, _, cwd, _ = data
    host.private_file(cwd / "stall", b"")
    with Server(world, root, frame(*data)) as server:
        with server.connect_poll() as conn:
            pid = wait_launch(cwd, 1)
            if mode == "peer":
                conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                conn.close()
                # A queued health request must finish after supervision joins.
                assert server.get("/healthz") == {"serviceName": "noko"}
            elif mode == "catalog":
                catalog(fixture_binary, world, "switch", root, "blue")
                chunks = []
                while part := conn.recv(4096):
                    chunks.append(part)
                head, split, payload = b"".join(chunks).partition(b"\r\n\r\n")
                assert split and head.startswith(b"HTTP/1.1 200 ")
                no_sample(json.loads(payload))
                assert len(launches(cwd)) == 1
            server.stop()
            gone(pid)
        assert not world.record.exists()


def expiry_case(work, binary, fixture_binary):
    world, *data = fixture(work, binary, fixture_binary, "legacy")
    root, _, _, cwd, _ = data
    expiry = clock_ms() + 4_000
    with Server(world, root, frame(*data, expiry=expiry)) as server:
        while clock_ms() < expiry:
            time.sleep(min(0.05, max(0, (expiry - clock_ms()) / 1000)))
        no_sample(server.query(QUERY), "expired_grant")
        assert not launches(cwd)
        server.stop()


def suite(work, binary, fixture_binary):
    for active in ("legacy", "blue", "local"):
        world, *data = fixture(work, binary, fixture_binary, active)
        root, _, _, cwd, _ = data
        if active == "legacy":
            startup(world, data)
            refusal(world, ["--profile-dir", str(root), "--profile", "default", "--port", "0"], 1)
        else:
            with host.Server(world, "--profile-dir", root, "--profile", active) as ordinary:
                bootstrap(ordinary, active, desired=True)
                ordinary.stop()
            refusal(world, ["--profile-dir", str(root), "--profile", "default", "--port", "0"], 1)
        with Server(world, root, frame(*data)) as server:
            boot = bootstrap(server, "local")
            unsuccessful_requests(server, boot, cwd)
            check_values(server, cwd)
            old = server.token
            server.stop()
        assert not world.record.exists()
        if active == "legacy":
            with Server(world, root, frame(*data)) as next_server:
                assert old != next_server.token
                lines = [*next_server.headers(bearer=False), "Authorization: Bearer " + old]
                host.refused(next_server.post(POLL, lines), 401, "invalid_bearer")
                assert len(launches(cwd)) == 3
                next_server.stop()

    expiry_case(work, binary, fixture_binary)
    for mode in ("peer", "catalog", "stop"):
        cancellation(work, binary, fixture_binary, mode)


if __name__ == "__main__":
    if len(sys.argv) != 4 or sys.platform != "darwin":
        sys.exit(__doc__)
    suite(*(Path(arg).resolve(strict=True) for arg in sys.argv[1:]))
    print("quota-only serve offline cases passed")
