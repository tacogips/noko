#!/usr/bin/env python3
"""Acceptance of live instance environment control with real executables.

Usage: cli.py WORK NOKO... Every HOME, store, definition and socket is synthetic
and lives below WORK. Only local Unix and numeric loopback endpoints are used.
Each child is owned, bounded and reaped. Environment values are canaries that
are scanned for and never printed.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import signal
import socket
import subprocess
import sys
import tempfile
import time

CANARY = "SYNTHETIC-ENV-CANARY"
OPTIONS = ("--instance", "--profile", "--server", "--auth-token-file", "--output")
UPDATE = "mutation($input: JSON!) { updateWorkflowInstance(input: $input) }"
CHECKED = [0]


def check(condition, what):
    CHECKED[0] += 1
    if not condition:
        raise AssertionError(what)


def clean(data, what):
    check(CANARY.encode() not in data, f"{what}: a private value was observed")


def plan(text):
    return json.dumps({"format": "noko-local-v1", "id": "report", "entryStepId": "s",
                       "nodes": [{"id": "n", "kind": "literal", "text": text}],
                       "steps": [{"id": "s", "nodeId": "n"}], "transitions": []})


class World:
    def __init__(self, work, binary, name, deep=False):
        self.binary = str(binary)
        self.base = Path(tempfile.mkdtemp(prefix=name + ".", dir=work))
        parent = self.base
        if deep:
            # Far longer than the Unix socket address limit.
            for part in ("a" * 60, "b" * 60, "c" * 60):
                parent = parent / part
                parent.mkdir(mode=0o700)
        self.home = parent / "home"
        self.store = parent / "store"
        for path in (self.home, self.store):
            path.mkdir(mode=0o700)
            path.chmod(0o700)
        self.definition = self.base / "plan.json"
        self.define("first")
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.base),
                    "TMP": str(self.base), "TEMP": str(self.base), "XDG_CONFIG_HOME": str(self.base / "config"),
                    "XDG_DATA_HOME": str(self.base / "data"), "XDG_STATE_HOME": str(self.base / "state"),
                    "XDG_CACHE_HOME": str(self.base / "cache")}
        self.image = self.store / "instances.img"
        self.control = self.home / ".noko" / "serve-control"

    def define(self, text):
        self.definition.write_text(plan(text))
        self.definition.chmod(0o600)

    def run(self, *args, timeout=30):
        result = subprocess.run([self.binary, *map(str, args)], env=self.env, cwd=self.base,
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout)
        clean(result.stdout + result.stderr, "command")
        return result

    def instance(self, verb, *rest, profile="default", scope="user"):
        result = self.run("instance", verb, "--store", self.store, "--profile", profile, "--scope", scope, *rest)
        check(result.returncode == 0, f"instance {verb}: exit {result.returncode} {result.stderr!r}")
        return json.loads(result.stdout)

    def create(self, identity, revision=0, profile="default"):
        return self.instance("create", "--identity", identity, "--workflow", "report", "--definition",
                             self.definition, "--display-name", "Synthetic", "--if-revision", revision,
                             profile=profile)

    def revision(self, identity, profile="default"):
        return self.instance("show", "--identity", identity, profile=profile)["revision"]

    def patch(self, identity, names, profile="default"):
        """Add names through the historical GraphQL input of a one-shot host."""
        token = hashlib.sha256(os.urandom(32)).hexdigest()
        variables = {"input": {"identity": identity, "ifRevision": self.revision(identity, profile),
                               "configuration": {"environmentVariables": {
                                   name: f"{CANARY}-{at}" for at, name in enumerate(names)}}}}
        process = subprocess.Popen(
            [self.binary, "instance", "serve", "--store", str(self.store), "--profile", profile, "--scope", "user",
             "--once", "--allow", "write", "--historical"],
            env=self.env, cwd=self.base, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            process.stdin.write(token.encode() + b"\n")
            process.stdin.close()
            check(select.select([process.stdout], [], [], 20)[0], "no announced URL")
            match = re.fullmatch(rb"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", process.stdout.readline())
            check(match, "announced URL shape")
            port = int(match.group(1))
            body = json.dumps({"query": UPDATE, "variables": variables}).encode()
            head = (f"POST /graphql HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\n"
                    f"Content-Length: {len(body)}\r\nAuthorization: Bearer {token}\r\n\r\n").encode()
            with socket.create_connection(("127.0.0.1", port), timeout=15) as sock:
                sock.sendall(head + body)
                reply = read_all(sock)
            process.wait(timeout=30)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            out, err = process.stdout.read(), process.stderr.read()
            process.stdout.close()
            process.stderr.close()
        clean(reply + out + err, "patch host")
        check(b'"errors"' not in reply and b'"data"' in reply, "the patch was refused")

    def live_args(self, verb, identity, profile="default", output="json"):
        args = ["environment", verb, "--instance", identity, "--output", output]
        return args if profile == "default" else [*args, "--profile", profile]

    def expect(self, verb, identity, names, generation, profile="default"):
        result = self.run(*self.live_args(verb, identity, profile))
        check(result.returncode == 0 and not result.stderr, f"{verb} {identity}: {result.returncode} {result.stderr!r}")
        want = json.dumps({"instance": identity, "names": names, "generation": generation},
                          separators=(",", ":")) + "\n"
        check(result.stdout == want.encode(), f"{verb} {identity}: {result.stdout!r} wanted {want!r}")

    def refuse(self, verb, identity, reason, profile="default"):
        result = self.run(*self.live_args(verb, identity, profile))
        want = f"noko: error: environment.{verb}: {reason}\n".encode()
        check(result.returncode == 1 and not result.stdout and result.stderr == want,
              f"{verb} {identity}: want {reason}, got {result.returncode} {result.stderr!r}")


def read_all(sock):
    data = b""
    while True:
        try:
            chunk = sock.recv(65536)
        except ConnectionResetError:
            return data
        if not chunk:
            return data
        data += chunk


class Server:
    def __init__(self, world, *args, store=True, scope="user"):
        argv = [world.binary, "serve", "--port", "0", *args]
        if store:
            argv += ["--store", str(world.store), "--scope", scope]
        self.process = subprocess.Popen(argv, env=world.env, cwd=world.base, stdin=subprocess.DEVNULL,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            ready, _, _ = select.select([self.process.stdout], [], [], 30)
            check(ready, "no readiness line")
            match = re.fullmatch(rb"http://127\.0\.0\.1:([1-9][0-9]*)\n", os.read(self.process.stdout.fileno(), 256))
            check(match, "readiness line shape")
            self.port = int(match.group(1))
        except BaseException:
            self.kill()
            raise

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.kill()

    def kill(self):
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait(timeout=10)
        for stream in (self.process.stdout, self.process.stderr):
            if not stream.closed:
                data = stream.read()
                stream.close()
                clean(data, "killed host")

    def stop(self):
        self.process.send_signal(signal.SIGINT)
        out, err = self.process.communicate(timeout=10)
        clean(out + err, "host")
        check(self.process.returncode == 0 and out == b"" and err == b"", f"host exit {self.process.returncode}")

    def healthy(self):
        with socket.create_connection(("127.0.0.1", self.port), timeout=10) as sock:
            sock.sendall(f"GET /healthz HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n\r\n".encode())
            reply = read_all(sock)
        check(reply.startswith(b"HTTP/1.1 200 ") and reply.endswith(b'{"serviceName":"noko"}'), "health")


def arguments(work, binary):
    w = World(work, binary, "args")
    for tail in (["--help"], ["status", "--help"], ["reload", "--help"]):
        result = w.run("environment", *tail)
        check(result.returncode == 0 and not result.stderr, f"help {tail}")
        for option in OPTIONS:
            check(option.encode() in result.stdout, f"help {tail} omits {option}")
    pipe = w.base / "token.pipe"
    os.mkfifo(pipe, 0o600)
    named = ["--instance", "alpha"]
    bad = [["status"], ["reload"], ["status", "--instance", "a/b"], ["status", *named, *named],
           ["status", *named, "extra"], ["status", *named, "--unknown"], ["status", *named, "--output", "jsonl"],
           ["status", *named, "--output", "table"], ["status", "--profile", "bad/name"],
           ["reload", "--profile", "bad/name"], ["reload", *named, "--profile", "bad/name"],
           ["status", *named, "--mode", "remote"], ["status", *named, "--server", "http://127.0.0.1:1"],
           ["status", *named, "--auth-token-file", str(pipe)],
           ["status", *named, "--profile-dir", str(w.base), "--profile", "dev"]]
    for tail in bad:
        result = w.run("environment", *tail, timeout=10)
        check(result.returncode == 2 and not result.stdout and b"usage" in result.stderr, f"usage {tail}")
    for tail in (["status", "--server", "http://example.test"], ["reload", *named, "--server=http://10.0.0.1"]):
        result = w.run("environment", *tail)
        check(result.returncode == 2 and not result.stdout and b"invalid server URL" in result.stderr, f"server {tail}")
    # Complete selectors, so only the profile can cause the refusal.
    listed = w.run("instance", "list", "--store", w.store, "--profile", "bad/name", "--scope", "user")
    check(listed.returncode == 2 and not listed.stdout, "instance list profile")
    check(not any(w.home.iterdir()), "help or usage created state")
    for verb in ("status", "reload"):
        w.refuse(verb, "alpha", "app_not_running")
    check(not any(w.home.iterdir()) and not any(w.store.iterdir()), "a missing host was repaired")


def lifecycle(work, binary):
    w = World(work, binary, "live")
    w.create("alpha")
    w.create("beta")
    w.create("empty")
    # The same selectors with a valid profile are admitted.
    w.instance("list")
    w.patch("alpha", ["b_two", "Z_one", "A_three"])
    w.patch("beta", ["ONLY_BETA"])
    old = ["A_three", "Z_one", "b_two"]
    new = ["A_three", "Z_one", "_added", "b_two"]
    with Server(w) as server:
        w.expect("status", "alpha", old, 0)
        w.expect("status", "alpha", old, 0)
        w.patch("alpha", ["_added"])
        w.expect("status", "alpha", old, 0)
        w.expect("reload", "alpha", new, 1)
        w.expect("status", "alpha", new, 1)
        w.expect("reload", "alpha", new, 2)
        w.expect("status", "beta", ["ONLY_BETA"], 0)
        w.expect("reload", "empty", [], 1)
        racers = [subprocess.Popen([w.binary, *w.live_args("reload", "alpha")], env=w.env, cwd=w.base,
                                   stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                  for _ in range(2)]
        results = []
        for process in racers:
            out, err = process.communicate(timeout=30)
            clean(out + err, "race")
            check(process.returncode == 0, "raced reload failed")
            results.append(json.loads(out)["generation"])
        check(sorted(results) == [3, 4], f"raced generations {results}")
        text = w.run(*w.live_args("status", "alpha", output="text"))
        check(text.stdout == b"instance: alpha\ngeneration: 4\nnames: A_three,Z_one,_added,b_two\n", "text form")
        server.healthy()
        check(w.run("serve", "status").returncode == 0 and w.run("serve", "overview").returncode == 0, "probes")
        server.stop()
    check(not (w.control / "default" / "control.sock").exists(), "socket left behind")
    for verb in ("status", "reload"):
        w.refuse(verb, "alpha", "app_not_running")
    with Server(w) as server:
        w.expect("status", "alpha", new, 0)
        server.stop()


def refusals(work, binary):
    w = World(work, binary, "refuse")
    w.create("alpha")
    w.patch("alpha", ["FIRST"])
    with Server(w) as server:
        w.expect("status", "alpha", ["FIRST"], 0)
        older = w.image.read_bytes()
        w.patch("alpha", ["SECOND"])
        w.expect("reload", "alpha", ["FIRST", "SECOND"], 1)
        newer = w.image.read_bytes()

        def restored(generation):
            w.image.write_bytes(newer)
            w.expect("reload", "alpha", ["FIRST", "SECOND"], generation)

        w.refuse("reload", "missing", "instance_not_found")
        w.image.write_bytes(older)
        for verb in ("status", "reload"):
            w.refuse(verb, "alpha", "instance_stale")
        # Same revision as the observed image with other names.
        w.patch("alpha", ["OTHER"])
        w.refuse("reload", "alpha", "instance_conflict")
        restored(2)
        w.image.write_bytes(b"not a database")
        w.refuse("reload", "alpha", "store_corrupt")
        restored(3)
        w.image.chmod(0o644)
        w.refuse("reload", "alpha", "store_unsafe")
        w.image.chmod(0o600)
        restored(4)
        removed = w.instance("remove", "--identity", "alpha", "--if-revision", w.revision("alpha"))["revision"]
        for verb in ("status", "reload"):
            w.refuse(verb, "alpha", "instance_not_found")
        w.define("second")
        w.create("alpha", removed)
        w.refuse("reload", "alpha", "instance_binding_changed")
        server.healthy()
        server.stop()
    with Server(w, scope="project") as server:
        w.refuse("status", "alpha", "instance_not_found")
        server.stop()
    with Server(w, store=False) as server:
        w.refuse("status", "alpha", "instance_store_unconfigured")
        server.healthy()
        server.stop()


def profiles(work, binary):
    w = World(work, binary, "profiles", deep=True)
    w.create("alpha")
    w.create("alpha", profile="team")
    w.patch("alpha", ["DEFAULT_NAME"])
    w.patch("alpha", ["TEAM_NAME"], profile="team")
    with Server(w) as first:
        w.expect("reload", "alpha", ["DEFAULT_NAME"], 1)
        w.refuse("status", "alpha", "app_not_running", profile="team")
        with Server(w, "--profile", "team") as second:
            w.expect("status", "alpha", ["TEAM_NAME"], 0, profile="team")
            # One publication per HOME. The older owner is no longer the published one.
            w.refuse("reload", "alpha", "publication_stale")
            second.stop()
        first.healthy()
        first.stop()


def request(verb, profile, identity):
    payload = bytes([1, verb, len(profile)]) + profile + bytes([len(identity)]) + identity
    return len(payload).to_bytes(2, "big") + payload


def connect(directory):
    """Connect by the short name, as the path may exceed the address limit."""
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(15)
    before = os.getcwd()
    os.chdir(directory)
    try:
        sock.connect("control.sock")
    finally:
        os.chdir(before)
    return sock


def send_frame(directory, data):
    with connect(directory) as sock:
        try:
            sock.sendall(data)
            sock.shutdown(socket.SHUT_WR)
        except OSError:
            pass
        return read_all(sock)


def ownership(work, binary):
    w = World(work, binary, "owner")
    w.create("alpha")
    w.patch("alpha", ["ONE"])
    directory = w.control / "default"
    path = directory / "control.sock"
    with Server(w) as server:
        check(os.lstat(directory).st_mode & 0o7777 == 0o700, "directory mode")
        check(os.lstat(path).st_mode & 0o170777 == 0o140600, "socket mode")
        w.expect("status", "alpha", ["ONE"], 0)
        second = w.run("serve", "--port", "0", "--store", w.store, "--scope", "user")
        check(second.returncode == 1 and not second.stdout
              and second.stderr == b"noko serve: error: cannot own the private control socket\n", "second owner")
        w.expect("status", "alpha", ["ONE"], 0)

        # The successful reply holds exactly the identity, names and generation.
        payload = bytes([1, 0]) + bytes(8) + bytes([5]) + b"alpha" + bytes([1, 3]) + b"ONE"
        reply = send_frame(directory, request(0, b"default", b"alpha"))
        clean(reply, "control reply")
        check(reply == len(payload).to_bytes(2, "big") + payload, "control reply shape")

        bad_request = bytes([0, 2, 1, 1])
        for data in (bytes([0, 9, 1]), request(1, b"default", b"alpha") + b"x", b"\xff" * 5000,
                     request(7, b"default", b"alpha"), request(1, b"default", b"a/b")):
            check(send_frame(directory, data) in (bad_request, b""), "malformed frame accepted")
        check(send_frame(directory, request(1, b"team", b"alpha")) == bytes([0, 2, 1, 2]), "foreign profile")
        w.expect("status", "alpha", ["ONE"], 0)

        with connect(directory) as stalled:
            stalled.sendall(b"\x00")
            started = time.monotonic()
            server.healthy()
            w.expect("status", "alpha", ["ONE"], 0)
            check(stalled.recv(64) == b"", "a stalled request got a reply")
            check(4 <= time.monotonic() - started <= 10, "control deadline")

        # A replacement is neither trusted nor removed.
        os.rename(path, directory / "moved.sock")
        path.write_bytes(b"keep")
        w.refuse("reload", "alpha", "control_unsafe")
        server.stop()
    check(path.read_bytes() == b"keep", "replacement removed")
    refused = w.run("serve", "--port", "0", "--store", w.store, "--scope", "user")
    check(refused.returncode == 1 and not refused.stdout, "preexisting entry accepted")
    with Server(w, store=False) as server:
        server.healthy()
        server.stop()
    check(path.read_bytes() == b"keep", "preexisting entry removed")
    path.unlink()
    (directory / "moved.sock").unlink()

    # A killed owner leaves a dead endpoint, which is never repaired.
    with Server(w) as server:
        w.expect("reload", "alpha", ["ONE"], 1)
    w.refuse("status", "alpha", "app_not_running")
    check(path.exists(), "the client removed the dead endpoint")
    path.unlink()
    with Server(w) as server:
        w.expect("status", "alpha", ["ONE"], 0)
        server.stop()

    # A failed publication leaves no socket.
    record = w.home / ".noko" / "serve-web.json"
    record.symlink_to(w.definition)
    failed = w.run("serve", "--port", "0", "--store", w.store, "--scope", "user")
    check(failed.returncode == 1 and not path.exists(), "failed startup left a socket")
    record.unlink()


def main(argv):
    if len(argv) < 3:
        sys.exit("usage: cli.py WORK NOKO...")
    work = Path(argv[1]).resolve(strict=True)
    for binary in argv[2:]:
        binary = Path(binary).resolve(strict=True)
        for case in (arguments, lifecycle, refusals, profiles, ownership):
            case(work, binary)
            print(f"ok {binary.parent.name} {case.__name__}", flush=True)
    print(f"{CHECKED[0]} checks")


if __name__ == "__main__":
    main(sys.argv)
