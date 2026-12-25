#!/usr/bin/env python3
"""Model discovery through the real CLI (design section 11, cases 1 to 9).

    check.py WORK DEBUG_NOKO SPEED_NOKO TIMING_NOKO

Every run has a synthetic private HOME. Lists come from a loopback server and a
fake `codex`, providers are recording fakes, and every model name is invented.
TIMING_NOKO is built with -define:MODELFETCH_TIME_DIVISOR=20 and only serves
the stalled and trickled cases. Expected bytes are computed here, with this
file's own models.conf renderer.
"""

from __future__ import annotations

import json
import os
import pathlib
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]

ROUTES = ("claude-code", "codex", "cursor", "cursor-acp", "kiro-acp", "muse-acp", "opencode-acp", "pi-rpc",
          "antigravity", "openai", "anthropic", "gemini", "openrouter", "cursor-api")
TOKEN = "loopback-fixture-token"


def check(condition, message):
    if not condition:
        raise SystemExit(f"FAIL: {message}")


def render(revision, routes):
    """The canonical models.conf bytes of {route: {user, default, previous, source, fetched, models}}."""
    out = ["format=noko-models-1", f"revision={revision}"]
    for route in ROUTES:
        entry = routes.get(route)
        if not entry:
            continue
        out.append(f"route={route}")
        if entry.get("user"):
            out.append(f"user={entry['user']}")
        if entry.get("source"):
            for key in ("default", "previous"):
                if entry.get(key):
                    out.append(f"{key}={entry[key]}")
            out.append(f"source={entry['source']}")
            out.append(f"fetched={entry['fetched']}")
            out += [f"model={name}" for name in entry["models"]]
    return ("\n".join(out) + "\n").encode()


class Home:
    count = 0

    def __init__(self, work):
        Home.count += 1
        self.path = work / f"home{Home.count:03d}"
        self.path.mkdir(mode=0o700)
        self.file = self.path / ".noko" / "nokoapp" / "models.conf"

    def env(self, extra=None):
        env = {"PATH": "/usr/bin:/bin", "HOME": str(self.path), "TMPDIR": str(self.path)}
        env.update(extra or {})
        return env

    def write(self, data: bytes):
        for directory in (self.path / ".noko", self.file.parent):
            directory.mkdir(mode=0o700, exist_ok=True)
            directory.chmod(0o700)
        self.file.write_bytes(data)
        self.file.chmod(0o600)

    def state(self):
        """Identity and bytes of the file, to show that nothing was published."""
        if not self.file.exists():
            return None
        info = self.file.stat()
        return info.st_ino, info.st_mtime_ns, self.file.read_bytes()


def run(binary, home, *args, extra=None, stdin=b"", pass_fds=(), timeout=60, cwd=None):
    return subprocess.run([binary, *args], env=home.env(extra), input=stdin, capture_output=True,
                          timeout=timeout, pass_fds=pass_fds, cwd=cwd or str(home.path))


class Server:
    """A raw loopback HTTP server: `answer(conn, request)` writes whatever it likes."""

    def __init__(self, answer):
        self.answer = answer
        self.requests = []
        self.connections = 0
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(16)
        self.listener.settimeout(0.05)
        self.port = self.listener.getsockname()[1]
        self.stopping = threading.Event()
        self.threads = []
        self.thread = threading.Thread(target=self.serve)
        self.thread.start()

    def serve(self):
        while not self.stopping.is_set():
            try:
                conn, _ = self.listener.accept()
            except TimeoutError:
                continue
            self.connections += 1
            worker = threading.Thread(target=self.handle, args=(conn,))
            worker.start()
            self.threads.append(worker)

    def handle(self, conn):
        with conn:
            conn.settimeout(10)
            data = b""
            try:
                while b"\r\n\r\n" not in data:
                    piece = conn.recv(65536)
                    if not piece:
                        return
                    data += piece
                head, _, body = data.partition(b"\r\n\r\n")
                lines = head.decode("latin-1").split("\r\n")
                headers = {}
                for line in lines[1:]:
                    name, _, value = line.partition(":")
                    headers[name.lower()] = value.strip()
                length = int(headers.get("content-length", "0"))
                while len(body) < length:
                    piece = conn.recv(65536)
                    if not piece:
                        break
                    body += piece
                request = {"line": lines[0], "headers": headers, "body": body, "raw": data}
                self.requests.append(request)
                self.answer(conn, request)
            except OSError:
                pass

    def close(self):
        self.stopping.set()
        self.thread.join(10)
        for worker in self.threads:
            worker.join(10)
        self.listener.close()


def reply(body, status="200 OK", kind="application/json", extra="", length=None):
    def answer(conn, _request):
        head = f"HTTP/1.1 {status}\r\nContent-Type: {kind}\r\nConnection: close\r\n{extra}"
        head += f"Content-Length: {len(body) if length is None else length}\r\n\r\n"
        conn.sendall(head.encode() + body)
    return answer


def data_list(*names):
    return json.dumps({"data": [{"id": n} for n in names], "has_more": False}).encode()


# source -> (route, request line, provider headers, body, listed names)
SOURCES = {
    "anthropic-models-api": ("anthropic", "GET /v1/models?limit=1000 HTTP/1.1",
                             {"authorization": f"Bearer {TOKEN}", "anthropic-version": "2026-10-21"},
                             data_list("fake-a1", "vend/fake@1:free[x]"), ["fake-a1", "vend/fake@1:free[x]"]),
    "openai-models-api": ("openai", "GET /v1/models HTTP/1.1", {"authorization": f"Bearer {TOKEN}"},
                          data_list("fake-o1", "fake-o2"), ["fake-o1", "fake-o2"]),
    "gemini-models-api": ("gemini", "GET /v1beta/models?pageSize=1000 HTTP/1.1", {"x-goog-api-key": TOKEN},
                          b'{"models":[{"name":"models/fake-g1"}]}', ["fake-g1"]),
    "openrouter-models-api": ("openrouter", "GET /api/v1/models HTTP/1.1", {},
                              data_list("vend/fake-r1"), ["vend/fake-r1"]),
    "models-dev": ("claude-code", "GET /api.json HTTP/1.1", {},
                   json.dumps({"anthropic": {"models": {"fake-d1": {}, "fake-d2": {}}},
                               "other": {"models": {"nope": {}}}}).encode(), ["fake-d1", "fake-d2"]),
}


def refresh(binary, home, route, source, port, **kw):
    return run(binary, home, "model", "refresh", "--route", route, "--source", source,
               "--test-loopback", str(port), **kw)


def case_success(binary, work):
    for source, (route, line, headers, body, names) in SOURCES.items():
        home = Home(work)
        server = Server(reply(body))
        before = int(time.time())
        try:
            done = refresh(binary, home, route, source, server.port)
        finally:
            server.close()
        check(done.returncode == 0, f"{source}: exit {done.returncode} {done.stderr!r}")
        check(len(server.requests) == 1, f"{source}: {len(server.requests)} requests")
        request = server.requests[0]
        check(request["line"] == line, f"{source}: request line {request['line']!r}")
        want = {"host": f"127.0.0.1:{server.port}", "accept": "application/json", "user-agent": "noko", "connection": "close", **headers}
        got = dict(request["headers"])
        check(got.pop("content-length", "0") == "0" and got == want, f"{source}: headers {request['headers']}")
        data = home.file.read_bytes()
        fetched = next(int(row[8:]) for row in data.decode().splitlines() if row.startswith("fetched="))
        check(before <= fetched <= int(time.time()), f"{source}: fetch time {fetched}")
        expected = render(1, {route: {"source": "test-loopback", "fetched": fetched, "models": names}})
        check(data == expected, f"{source}: file {data!r}")
        hint = f"set a default with: noko model default set --route {route} MODEL\n"
        check(done.stdout.decode() == f"route: {route}\nsource: test-loopback\nmodels: {len(names)}\n"
              f"default: none\nprevious: none\nrevision: 1\n{hint}", f"{source}: output {done.stdout!r}")
    print("case 1: each HTTP source sends the fixed request and publishes the expected bytes")


def stalled(conn, _request):
    time.sleep(3)


def trickled(conn, _request):
    conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 1000\r\n\r\n")
    for _ in range(40):
        time.sleep(0.2)
        conn.sendall(b" ")


def case_failures(binary, timing, work):
    home = Home(work)
    good = Server(reply(data_list("fake-kept")))
    try:
        check(refresh(binary, home, "openai", "openai-models-api", good.port).returncode == 0, "seed refresh")
    finally:
        good.close()
    check(run(binary, home, "model", "default", "set", "--route", "openai", "fake-user").returncode == 0, "seed user")
    state = home.state()

    second = Server(reply(data_list("fake-evil")))
    closed = socket.socket()
    closed.bind(("127.0.0.1", 0))
    closed_port = closed.getsockname()[1]
    closed.close()
    cases = (
        ("401", reply(b"{}", "401 Unauthorized"), "status", binary),
        ("429", reply(b"{}", "429 Too Many Requests"), "status", binary),
        ("500", reply(b"{}", "500 Internal Server Error"), "status", binary),
        ("stalled head", stalled, "timeout", timing),
        ("trickled body", trickled, "timeout", timing),
        ("short body", reply(b'{"data":[', length=100), "truncated", binary),
        ("oversized body", reply(b"", length=5 * 1024 * 1024), "too_large", binary),
        ("redirect", reply(b"", "302 Found", extra=f"Location: http://127.0.0.1:{second.port}/v1/models\r\n"), "redirect", binary),
        ("content type", reply(data_list("fake"), kind="text/html"), "content_type", binary),
        ("encoding", reply(data_list("fake"), extra="Content-Encoding: gzip\r\n"), "malformed", binary),
        ("empty list", reply(data_list()), "empty", binary),
        ("malformed", reply(b'{"data":[}'), "malformed", binary),
        ("has_more", reply(b'{"data":[{"id":"fake"}],"has_more":true}'), "partial", binary),
        ("bad model", reply(data_list("fake", "bad name")), "bad_model", binary),
        ("closed port", None, "connect", binary),
    )
    try:
        for label, answer, reason, program in cases:
            server = None if answer is None else Server(answer)
            try:
                done = refresh(program, home, "openai", "openai-models-api", closed_port if server is None else server.port)
            finally:
                if server is not None:
                    server.close()
            check(done.returncode == 1 and done.stdout == b"", f"{label}: exit {done.returncode} {done.stdout!r}")
            check(done.stderr.decode() == f"noko: error: model: refresh openai: {reason}\n", f"{label}: {done.stderr!r}")
            check(home.state() == state, f"{label}: the file changed")
            shown = run(binary, home, "model", "default", "show", "--route", "openai")
            check(shown.returncode == 0 and b"model=fake-user origin=user" in shown.stdout, f"{label}: show {shown.stdout!r}")
        check(second.connections == 0, "the redirect target was contacted")
    finally:
        second.close()
    check(b"MODELFETCH" not in pathlib.Path(binary).read_bytes(), "the production binary names the timing define")
    print(f"case 2: {len(cases)} failures report their reason and leave the file untouched")


def key_file(work, name, data: bytes, mode=0o600):
    path = work / name
    path.write_bytes(data)
    path.chmod(mode)
    return path


def case_privacy(binary, work):
    home = Home(work)
    home.write(render(3, {"openrouter": {"user": "canary-stored-model"}}))
    trap = Server(reply(b"{}"))
    canaries = {
        "USER": "canary-user", "LOGNAME": "canary-user", "HOSTNAME": "canary-host",
        "OPENAI_API_KEY": "canary-openai-key", "ANTHROPIC_API_KEY": "canary-anthropic-key",
        "http_proxy": f"http://127.0.0.1:{trap.port}", "https_proxy": f"http://127.0.0.1:{trap.port}",
        "HTTP_PROXY": f"http://127.0.0.1:{trap.port}", "ALL_PROXY": f"http://127.0.0.1:{trap.port}",
    }
    cwd = work / "canary-cwd"
    cwd.mkdir()
    try:
        for source, (route, _, _, body, _) in SOURCES.items():
            server = Server(reply(body))
            try:
                done = refresh(binary, home, route, source, server.port, extra=canaries, cwd=str(cwd))
            finally:
                server.close()
            check(done.returncode == 0, f"privacy {source}: {done.stderr!r}")
            sent = b"".join(r["raw"] for r in server.requests)
            seen = sent + done.stdout + done.stderr
            for word in (b"canary", str(home.path).encode()):
                check(word not in seen, f"privacy {source}: {word!r} left the process")
        check(trap.connections == 0, "a proxy variable was used")

        # A key never reaches a keyless source: refused before any connection.
        server = Server(reply(data_list("fake")))
        try:
            with key_file(work, "key", b"canary-secret-key\n").open("rb") as key:
                done = run(binary, home, "model", "refresh", "--route", "openrouter",
                           "--credential-fd", str(key.fileno()), pass_fds=(key.fileno(),))
            check(done.returncode == 2 and b"canary" not in done.stderr, f"keyless with key: {done.returncode} {done.stderr!r}")
            with key_file(work, "key2", b"canary-secret-key\n").open("rb") as key:
                done = run(binary, home, "model", "refresh", "--route", "openai", "--test-loopback", str(server.port),
                           "--credential-fd", str(key.fileno()), pass_fds=(key.fileno(),))
            check(done.returncode == 2, f"loopback with key: {done.returncode} {done.stderr!r}")
            check(server.connections == 0, "a refused command connected")
        finally:
            server.close()

        # A key file others can read, or with control bytes, is refused unread by any server.
        for name, data, mode in (("loose", b"canary-secret-key\n", 0o644), ("ctrl", b"canary\x01key\n", 0o600),
                                 ("empty", b"\n", 0o600), ("long", b"k" * 4097, 0o600)):
            with key_file(work, name, data, mode).open("rb") as key:
                done = run(binary, home, "model", "refresh", "--route", "openai",
                           "--credential-fd", str(key.fileno()), pass_fds=(key.fileno(),))
            check(done.returncode == 1 and done.stderr.endswith(b"refresh openai: credential\n") and b"canary" not in done.stderr,
                  f"key {name}: {done.returncode} {done.stderr!r}")
    finally:
        trap.close()
    print("case 3: nothing about the user or host is sent, proxies are ignored, keys stay with their provider")


FAKE_CODEX = '''#!{python} -I
import json, os, sys, time
scenario = {scenario!r}
record = {record!r}
with open(record, "a") as out:
    out.write(json.dumps({{"argv": sys.argv[1:], "env": sorted(os.environ), "cwd": os.getcwd(),
                          "listing": os.listdir("."), "pid": os.getpid()}}) + "\\n")
def emit(value):
    print(json.dumps(value), flush=True)
page = 0
for line in sys.stdin:
    message = json.loads(line)
    method = message.get("method")
    if method == "initialize":
        emit({{"id": message["id"], "result": {{}}}})
    elif method == "model/list":
        page += 1
        assert message["params"]["limit"] == 200 and message["params"]["includeHidden"] is False
        emit({{"method": "account/updated", "params": {{}}}})
        rows = [{{"model": "fake-c%d" % page, "isDefault": False}}]
        cursor = None
        if scenario == "default":
            rows.append({{"model": "fake-default-1", "isDefault": True}})
        if scenario == "two_defaults":
            rows = [{{"model": "a", "isDefault": True}}, {{"model": "b", "isDefault": True}}]
        if scenario == "two_pages":
            cursor = None if page == 2 else "next"
            assert page == 1 or message["params"]["cursor"] == "next"
        if scenario == "endless":
            cursor = "more%d" % page
        if scenario == "garbage":
            print("not json", flush=True)
            continue
        if scenario == "early_exit":
            sys.exit(3)
        if scenario == "hang":
            time.sleep(30)
        emit({{"id": message["id"], "result": {{"data": rows, "nextCursor": cursor}}}})
'''


def gone(pid):
    for _ in range(100):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        time.sleep(0.05)
    return False


def case_codex(binary, timing, work):
    cases = (
        ("default", None, "fake-default-1", ["fake-c1", "fake-default-1"]),
        ("no_default", None, "", ["fake-c1"]),
        ("two_pages", None, "", ["fake-c1", "fake-c2"]),
        ("two_defaults", "malformed", None, None),
        ("endless", "partial", None, None),
        ("garbage", "malformed", None, None),
        ("early_exit", "child", None, None),
        ("hang", "timeout", None, None),
        ("missing", "launch", None, None),
    )
    for scenario, reason, default, names in cases:
        home = Home(work)
        base = home.path
        record = base / "record"
        codex = base / "codex"
        if scenario != "missing":
            codex.write_text(FAKE_CODEX.format(python=sys.executable, scenario=scenario, record=str(record)))
            codex.chmod(0o700)
        done = run(timing if scenario == "hang" else binary, home, "model", "refresh", "--route", "codex",
                   "--authorize-launch", "--codex", str(codex), extra={"CODEX_HOME": str(base), "CANARY_VAR": "x"})
        if reason is None:
            check(done.returncode == 0, f"codex {scenario}: {done.stderr!r}")
            data = home.file.read_bytes()
            fetched = next(int(row[8:]) for row in data.decode().splitlines() if row.startswith("fetched="))
            entry = {"source": "codex-app-server", "fetched": fetched, "models": names, "default": default}
            check(data == render(1, {"codex": entry}), f"codex {scenario}: {data!r}")
        else:
            check(done.returncode == 1 and done.stderr.decode() == f"noko: error: model: refresh codex: {reason}\n",
                  f"codex {scenario}: {done.returncode} {done.stderr!r}")
            check(not home.file.exists(), f"codex {scenario}: a file appeared")
        if scenario == "missing":
            continue
        seen = json.loads(record.read_text().splitlines()[0])
        check(seen["argv"] == ["app-server"], f"codex {scenario}: argv {seen['argv']}")
        extras = {"LC_CTYPE", "__CF_USER_TEXT_ENCODING"}
        check(sorted(set(seen["env"]) - extras) == ["CODEX_HOME", "HOME", "LANG", "PATH", "TMPDIR"],
              f"codex {scenario}: env {seen['env']}")
        check(seen["listing"] == [] and not os.path.exists(seen["cwd"]), f"codex {scenario}: working directory")
        check(gone(seen["pid"]), f"codex {scenario}: the child remains")
    print("case 4: codex listing fakes")


def case_user_wins_and_parallel(binary, work):
    home = Home(work)
    server = Server(reply(data_list("fake-list")))
    try:
        check(run(binary, home, "model", "default", "set", "--route", "openai", "fake-user").returncode == 0, "set")
        check(refresh(binary, home, "openai", "openai-models-api", server.port).returncode == 0, "refresh")
        check(b"user=fake-user\n" in home.file.read_bytes(), "the user default did not survive a refresh")
        accepted = 2
        for round_ in range(20):
            commands = (
                ["model", "default", "set", "--route", "openrouter", f"fake-{round_}"],
                ["model", "default", "clear", "--route", "cursor"],
                ["model", "refresh", "--route", "openai", "--source", "openai-models-api", "--test-loopback", str(server.port)],
            )
            running = [subprocess.Popen([binary, *args], env=home.env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                       for args in commands]
            for proc in running:
                _, err = proc.communicate(timeout=60)
                check(proc.returncode == 0, f"parallel round {round_}: {err!r}")
                accepted += 1
            data = home.file.read_bytes()
            check(f"revision={accepted}\n".encode() in data, f"parallel round {round_}: revision {data!r}")
            check(b"user=fake-user\n" in data and f"user=fake-{round_}\n".encode() in data, f"lost a user value {data!r}")
            shown = run(binary, home, "model", "default", "show")
            check(shown.returncode == 0, f"parallel round {round_}: file invalid {shown.stderr!r}")
    finally:
        server.close()
    print("case 5: a user default survives refresh and parallel writers lose nothing")


RECORDER = '''#!{python} -I
import json, sys
with open({record!r}, "w") as out:
    out.write(json.dumps(sys.argv[1:]))
sys.exit(3)
'''

OPEN_NAME = "vend/fake@1:free[x]"
# route -> the model for its rule
NAMES = {
    "claude-code": "Fake.model_1:x-2", "codex": "Fake.model_1:x-2", "cursor": "Fake.model_1-2", "pi-rpc": "openrouter/fake:x",
    "antigravity": OPEN_NAME, "cursor-acp": OPEN_NAME, "kiro-acp": OPEN_NAME, "opencode-acp": OPEN_NAME, "muse-acp": OPEN_NAME,
    "openai": OPEN_NAME, "anthropic": OPEN_NAME, "openrouter": OPEN_NAME, "cursor-api": OPEN_NAME, "gemini": "fake-1.0_x",
}
HTTP_BASE = {"openai": "/v1", "anthropic": "/v1", "gemini": "/v1beta", "openrouter": "/api/v1", "cursor-api": "/v0"}
PROTOCOLS = ("pi-rpc", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp")
FETCHABLE = ("claude-code", "codex", "openai", "anthropic", "gemini", "openrouter")
def agent_workflow(*steps):
    """A literal prompt followed by a chain of agent steps."""
    chain = ["seed", *steps]
    return {
        "format": "noko-local-v1", "id": "t", "entryStepId": "seed",
        "nodes": [{"id": "say", "kind": "literal", "text": "ask"}, {"id": "ag", "kind": "agent"}],
        "steps": [{"id": step, "nodeId": "say" if step == "seed" else "ag"} for step in chain],
        "transitions": [{"fromStepId": a, "target": {"kind": "local", "toStepId": b}} for a, b in zip(chain, chain[1:])],
    }


def private_dir(path):
    path.mkdir(mode=0o700, parents=True)
    path.chmod(0o700)
    return path


def script(path, text):
    path.write_text(text)
    path.chmod(0o700)
    return path


def peer_model(route, observed):
    """The model a protocol peer was given, "" for none, read from its observations."""
    seen = set()
    for row in (json.loads(line) for line in observed.read_text().splitlines()):
        if row.get("name") == "session/set_model":
            seen.add(row["model"])
        if row.get("model_arg"):
            seen.add(row["model_arg"])
        if row.get("name") == "set_model":
            check(row["provider"] == "openrouter", f"{route}: provider {row['provider']}")
            seen.add(row["model"])
        if row.get("kind") == "start" and "--model" in row["argv"]:
            seen.add(row["argv"][row["argv"].index("--model") + 1])
        if row.get("kind") == "opencode_config":
            seen.add(json.loads(row["config"]).get("model", ""))
    check(len(seen) <= 1, f"{route}: two models {seen}")
    return seen.pop() if seen else ""


class Route:
    """One launch of one route in a private tree, and the model it delivered."""

    def __init__(self, work, route):
        self.route = route
        self.home = Home(work)
        self.base = self.home.path

    def launch(self, binary, explicit):
        route, base = self.route, self.base
        for name in ("run", "store"):
            shutil.rmtree(base / name, ignore_errors=True)
        tree = private_dir(base / "run")
        flags = [] if explicit is None else ["--model", explicit]
        if route in ("claude-code", "cursor"):
            record = tree / "argv"
            exe = script(tree / "launcher", RECORDER.format(python=sys.executable, record=str(record)))
            work, home, tmp = (private_dir(tree / n) for n in ("work", "home", "tmp"))
            if route == "claude-code":
                args = ["ai", "run", "--authorize-launch", "--claude", str(exe), "--workdir", str(work), "--home", str(home), *flags]
            else:
                pair = [] if explicit is None else ["--model", explicit, "--grant-model", explicit]
                args = ["ai", "run", "--authorize-launch", "--cursor", str(exe), "--trusted-profile", "--workdir", str(work),
                        "--home", str(home), "--tmp-dir", str(tmp), *pair]
            done = run(binary, self.home, *args, "--", "hello")
            if not record.exists():
                return None, done
            argv = json.loads(record.read_text())
            return (argv[argv.index("--model") + 1] if "--model" in argv else ""), done
        if route in ("codex", "antigravity"):
            record = private_dir(tree / "record")
            role = "codex" if route == "codex" else "agy"
            fake = (ROOT / "tests/launch_profiles/fake_provider.py").read_text().replace("__RECORD__", str(record))
            exe = script(tree / role, f"#!{sys.executable}\n{fake}")
            wd = private_dir(tree / "wd")
            log = record / "launches.log"
            # The fake agy refuses a model it did not offer.
            (record / "offer-agy").write_text(NAMES["antigravity"])
            if route == "codex":
                home = private_dir(wd / "home")
                args = ["ai", "run", "--authorize-launch", "--codex", str(exe), "--trusted-profile", "--workdir", str(wd),
                        "--home", str(home), *flags, "--", "hello"]
            else:
                root = private_dir(tree / "root")
                wf = tree / "wf.json"
                wf.write_text(json.dumps(agent_workflow("a")))
                grant = [] if explicit is None else ["--grant-model", explicit]
                args = ["workflow", "run", "--store", str(private_dir(base / "store")), "--run-id", "1", "--authorize-launch", "--workdir", str(wd), "--default-profile", "agy",
                        "--profile", "agy", str(exe), str(root), *grant, str(wf)]
            done = run(binary, self.home, *args)
            if not log.exists():
                return None, done
            return json.loads(log.read_text().splitlines()[0])["model"], done
        if route in PROTOCOLS:
            child = (ROOT / "tests/protocol_routes/child.py").read_text()
            exe = script(tree / "peer", f"#!{sys.executable} -I\n{child}")
            options = "models" if route in ("cursor-acp", "kiro-acp") else ""
            pathlib.Path(f"{exe}.scenario").write_text(f"ok {options}".strip() + "\n")
            work, scratch = private_dir(tree / "work"), private_dir(tree / "scratch")
            pair = [] if explicit is None else ["--model", explicit, "--grant-model", explicit]
            done = run(binary, self.home, "ai", "run", "--authorize-launch", "--protocol", route, "--grant-launcher", route,
                       "--executable", str(exe), "--workdir", str(work), "--scratch-root", str(scratch), *pair, "--", "hello")
            observed = pathlib.Path(f"{exe}.obs")
            if not observed.exists():
                return None, done
            return peer_model(route, observed), done
        server = Server(reply(b"{}", "500 Internal Server Error"))
        try:
            url = f"http://127.0.0.1:{server.port}{HTTP_BASE[route]}"
            pair = [] if explicit is None else ["--model", explicit, "--grant-model", explicit]
            done = run(binary, self.home, "ai", "run", "--authorize-launch", "--http", route, "--grant-provider", route,
                       "--endpoint", url, "--grant-endpoint", url, "--test-loopback", *pair, "--", "hello")
        finally:
            server.close()
        if not server.requests:
            check(server.connections == 0, f"{route}: a connection without a request")
            return None, done
        request = server.requests[0]
        if route == "gemini":
            return request["line"].split("/models/")[1].split(":streamGenerateContent")[0], done

        def models(node):
            if isinstance(node, dict):
                for key, value in node.items():
                    if key == "model":
                        yield value if isinstance(value, str) else value.get("id")
                    else:
                        yield from models(value)
            elif isinstance(node, list):
                for value in node:
                    yield from models(value)
        found = list(models(json.loads(request["body"])))
        check(len(found) == 1, f"{route}: body {request['body']!r}")
        return found[0], done


def case_passthrough(binary, work):
    checked = 0
    for route in ROUTES:
        name = NAMES[route]
        launcher = Route(work, route)
        sources = [("explicit", name, None), ("user", None, {"user": name})]
        if route in FETCHABLE:
            fetched = {"source": "test-loopback", "fetched": 1, "default": name, "models": [name]}
            sources.append(("fetched", None, fetched))
        for origin, explicit, entry in sources:
            if entry is None:
                # An explicit model wins over a configured one and needs no usable file.
                launcher.home.write(b"corrupt\n")
            else:
                launcher.home.write(render(1, {route: entry}))
            got, done = launcher.launch(binary, explicit)
            check(got == name, f"{route} {origin}: delivered {got!r}, want {name!r}; {done.returncode} {done.stderr[-400:]!r}")
            checked += 1
    print(f"case 6: {checked} launches deliver the exact model bytes")


def case_none(binary, work):
    optional = ("claude-code", "codex")
    for route in ROUTES:
        launcher = Route(work, route)
        got, done = launcher.launch(binary, None)
        if route in optional:
            check(got in ("", None) and done.returncode != 2, f"{route}: without a model {got!r} {done.stderr!r}")
            if route == "claude-code":
                check(got == "", "plain claude must launch without --model")
        else:
            refreshable = route in ("claude-code", "codex", "openai", "anthropic", "gemini", "openrouter")
            hint = f"noko model refresh --route {route} or " if refreshable else ""
            want = (f"noko: error: model: {route} needs a model: pass one, or run {hint}"
                    f"noko model default set --route {route} MODEL\n")
            check(got is None and done.returncode == 2 and done.stderr.decode() == want,
                  f"{route}: {got!r} {done.returncode} {done.stderr!r}")
            stored = launcher.base / "store"
            check(not stored.exists() or not list(stored.iterdir()), f"{route}: a run was recorded")
        # A corrupt file refuses every defaulted launch.
        launcher.home.write(b"corrupt\n")
        got, done = launcher.launch(binary, None)
        check(got is None and done.returncode == 1 and done.stderr == b"noko: error: model: models_config_corrupt\n",
              f"{route} corrupt: {got!r} {done.returncode} {done.stderr!r}")
    print("case 7: no model means no argument or a refusal before any launch")


def case_durable(binary, work):
    home = Home(work)
    base = home.path
    old, new = "fake-sealed-1", "fake-sealed-2"
    record, store = private_dir(base / "record"), private_dir(base / "store")
    wd, root = private_dir(base / "wd"), private_dir(base / "root")
    fake = (ROOT / "tests/launch_profiles/fake_provider.py").read_text().replace("__RECORD__", str(record))
    exe = script(base / "claude", f"#!{sys.executable}\n{fake}")
    wf = base / "wf.json"
    wf.write_text(json.dumps(agent_workflow("a", "b")))
    (record / "hold-claude").write_text("")

    def config(revision, model):
        entry = {"source": "test-loopback", "fetched": 1, "default": model, "models": [model]}
        home.write(render(revision, {"claude-code": entry}))

    ident = ["--store", str(store), "--run-id", "1"]
    grant = ["--authorize-launch", "--workdir", str(wd), "--default-profile", "claude",
             "--profile", "claude", str(exe), str(root)]
    config(1, old)
    first = subprocess.Popen([binary, "workflow", "run", *ident, *grant, str(wf)], env=home.env(),
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    try:
        deadline = time.monotonic() + 30
        while not (record / "launch-claude").exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        check((record / "launch-claude").exists(), f"durable: no launch {first.poll()}")
        child = int((record / "launch-claude").read_text())
    finally:
        first.send_signal(signal.SIGKILL)
        first.communicate(timeout=30)
    os.kill(child, signal.SIGKILL)
    config(2, new)
    launches = (record / "launches.log").read_text().splitlines()
    check(len(launches) == 1 and json.loads(launches[0])["model"] == old, f"durable: {launches}")

    other = run(binary, home, "workflow", "resume", *ident, *grant, "--grant-model", new)
    check(other.returncode == 1 and other.stderr == b"noko: workflow resume: denied\n",
          f"durable: a different explicit model {other.returncode} {other.stderr!r}")
    inspect = run(binary, home, "workflow", "model", "inspect", *ident)
    check(inspect.returncode == 0 and old.encode() in inspect.stdout and new.encode() not in inspect.stdout,
          f"durable: inspect {inspect.stdout!r} {inspect.stderr!r}")
    resumed = run(binary, home, "workflow", "resume", *ident, *grant)
    check(b"denied" not in resumed.stderr and b'"ambiguous"' in resumed.stdout,
          f"durable: resume without --grant-model {resumed.returncode} {resumed.stdout[-300:]!r} {resumed.stderr!r}")
    after = (record / "launches.log").read_text().splitlines()
    check(after == launches, "durable: resume launched again")
    inspect = run(binary, home, "workflow", "model", "inspect", *ident)
    check(old.encode() in inspect.stdout and new.encode() not in inspect.stdout, "durable: the sealed model changed")
    print("case 8: a sealed run keeps its model after the default moves")


def case_list(binary, work):
    home = Home(work)
    done = run(binary, home, "model", "list", "--output", "json")
    check(done.returncode == 0 and done.stdout == b'{"models":[]}\n', f"list without config: {done.stdout!r} {done.stderr!r}")
    check(not (home.path / ".noko" / "nokoapp" / "models.conf").exists(), "list wrote a config")
    entry = {"source": "test-loopback", "fetched": 1, "default": "fake-x1", "models": ["fake-x1", "fake-x2"]}
    home.write(render(1, {"codex": entry}))
    done = run(binary, home, "model", "list", "--output", "json")
    check(done.returncode == 0, f"list: {done.stderr!r}")
    rows = {(m["backend"], m["id"]): m["sources"] for m in json.loads(done.stdout)["models"]}
    check(rows == {("codex", "fake-x1"): ["Default", "Reported"], ("codex", "fake-x2"): ["Reported"]}, f"list: {rows}")
    home.write(b"corrupt\n")
    done = run(binary, home, "model", "list")
    check(done.returncode == 1 and done.stderr == b"noko: error: model: models_config_corrupt\n", f"list corrupt: {done.stderr!r}")
    print("case 9: model list shows Default and Reported only from the file")


def main(argv):
    if len(argv) != 4:
        print(__doc__, file=sys.stderr)
        return 2
    work = pathlib.Path(argv[0]).resolve()
    work.mkdir(mode=0o700, parents=True, exist_ok=False)
    debug, speed, timing = [str(pathlib.Path(a).resolve()) if a else "" for a in argv[1:]]
    for label, binary in check_modes.given((("debug", debug), ("speed", speed))):
        out = private_dir(work / label)
        print(f"== {label}", flush=True)
        case_success(binary, out)
        case_failures(binary, timing, out)
        case_privacy(binary, out)
        case_codex(binary, timing, out)
        case_user_wins_and_parallel(binary, out)
        case_passthrough(binary, out)
        case_none(binary, out)
        case_durable(binary, out)
        case_list(binary, out)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
