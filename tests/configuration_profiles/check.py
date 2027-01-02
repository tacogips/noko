"""Loopback acceptance of `noko workflow serve --configuration-profiles`.

usage: check.py NOKO [NOKO...]

Every binary (checked and optimized) serves real authenticated requests over
private synthetic roots inside one owned run directory below the configured
build root. No ambient HOME, provider or external service is used. A failure
prints the evidence and exits 1.
"""
import fcntl
import json
import os
import pathlib
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading

REPO = pathlib.Path(__file__).resolve().parents[2]
TOKEN = "0123456789abcdef" * 4
FIELDS = "{ profile revision profiles }"
MUTATION = {
    "create-profile": "createProfileConfiguration",
    "switch-profile": "switchProfileConfiguration",
    "remove-profile": "removeProfileConfiguration",
}
failures = []
checked = 0


def check(cond, what, detail=""):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what} {detail}")


def mkpriv(path):
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def body_of(grant, revision, expected, name, fields=FIELDS):
    return json.dumps({
        "query": f"mutation M($i: ProfileConfigurationInput!) {{ {MUTATION[grant]}(input: $i) {fields} }}",
        "variables": {"i": {"expectedRevision": revision, "expectedProfile": expected, "name": name}},
    })


READ_BODY = json.dumps({"query": "{ configuration " + FIELDS + " }"})


def success(field, profile, revision, profiles):
    return {"data": {field: {"profile": profile, "revision": revision, "profiles": profiles}}}


def error_code(doc):
    try:
        return doc["errors"][0]["extensions"]["code"]
    except (KeyError, IndexError, TypeError):
        return None


class Env:
    def __init__(self, run, binary, label):
        self.bin = binary
        self.label = label
        self.base = mkpriv(run / label)
        self.home = mkpriv(self.base / "home")
        tmp = mkpriv(self.base / "tmp")
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home),
                    "TMPDIR": str(tmp), "TMP": str(tmp), "TEMP": str(tmp)}
        self.count = 0

    def cli(self, *args):
        return subprocess.run([self.bin, *map(str, args)], capture_output=True, text=True,
                              timeout=60, env=self.env, cwd=self.base)

    def root(self, init=True):
        self.count += 1
        path = mkpriv(self.base / f"root {self.count}")
        path = pathlib.Path(os.path.realpath(path))
        if init:
            res = self.cli("config", "init", "--profile-dir", path, "--profile", "default")
            check(res.returncode == 0, f"{self.label}: init default", res.stdout + res.stderr)
        return path

    def args(self, root, grant):
        return ["workflow", "serve", "--configuration-profiles", "--profile-dir", str(root),
                "--allow", grant, "--once"]


class Server:
    """One one-shot server. Always reaped by request() or close()."""

    def __init__(self, env, root, grant):
        self.env = env
        self.proc = subprocess.Popen([env.bin, *env.args(root, grant)], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     env=env.env, cwd=env.base)
        self.proc.stdin.write((TOKEN + "\n").encode())
        self.proc.stdin.close()
        line = self.proc.stdout.readline().decode()
        ok = line.startswith("http://127.0.0.1:") and line.endswith("/graphql\n")
        check(ok, f"{env.label}: announcement", repr(line))
        if not ok:
            self.close()
            raise SystemExit("server did not start")
        self.authority = line[len("http://"):-len("/graphql\n")]
        self.port = int(self.authority.split(":")[1])

    def headers(self):
        return [("Host", self.authority), ("Authorization", f"Bearer {TOKEN}"),
                ("Content-Type", "application/json")]

    def request(self, body, headers=None):
        data = body.encode()
        head = "POST /graphql HTTP/1.1\r\n"
        for name, value in (headers if headers is not None else self.headers()):
            head += f"{name}: {value}\r\n"
        head += f"Content-Length: {len(data)}\r\n\r\n"
        received = b""
        with socket.create_connection(("127.0.0.1", self.port), timeout=30) as conn:
            try:
                conn.sendall(head.encode() + data)
            except OSError:
                pass  # an early refusal may close before the body is sent
            try:
                while True:
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    received += chunk
            except ConnectionResetError:
                pass
        status, doc = 0, None
        if received.startswith(b"HTTP/1.1 "):
            status = int(received[9:12])
            payload = received.split(b"\r\n\r\n", 1)[-1]
            try:
                doc = json.loads(payload)
            except ValueError:
                doc = None
        code = self.close()
        check(code == 0, f"{self.env.label}: one-shot exit status", str(code))
        try:
            socket.create_connection(("127.0.0.1", self.port), timeout=2).close()
            check(False, f"{self.env.label}: listener closed after one request")
        except OSError:
            check(True, f"{self.env.label}: listener closed after one request")
        return status, doc

    def close(self):
        try:
            _, err = self.proc.communicate(timeout=70)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            _, err = self.proc.communicate()
        check(TOKEN.encode() not in err, f"{self.env.label}: no token on stderr")
        return self.proc.returncode


def call(env, root, grant, body):
    return Server(env, root, grant).request(body)


def index(root):
    path = root / ".profiles"
    return path.read_bytes() if path.exists() else None


def write_private(path, data):
    path.write_bytes(data)
    os.chmod(path, 0o600)


def seed(root, revision):
    write_private(root / ".profiles", (
        f"format=noko-profiles-1\nrevision={revision}\nactive=default\n"
        "profile=default 0000000000000000\n").encode())


def store_root(root, name):
    for line in (root / ".profiles").read_text().splitlines():
        if line.startswith(f"profile={name} "):
            generation = line.split(" ")[1]
            return root if generation == "0" * 16 else root / f".g-{generation}"
    return None


def show(env, root, name):
    res = env.cli("config", "show", "--profile-dir", root, "--profile", name, "--output", "json")
    check(res.returncode == 0, f"{env.label}: show {name}", res.stdout + res.stderr)
    return json.loads(res.stdout)["data"] if res.returncode == 0 else None


def suite_arguments(env):
    help_proc = subprocess.Popen([env.bin, "workflow", "serve", "--configuration-profiles", "--help"],
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 env=env.env, cwd=env.base)
    help_proc.wait(timeout=30)  # stdin is still open
    out, err = help_proc.communicate()
    text = out.decode()
    check(help_proc.returncode == 0 and not err, f"{env.label}: help offline", err.decode())
    for word in ("ProfileConfigurationInput", "createProfileConfiguration", "switchProfileConfiguration",
                 "removeProfileConfiguration", "64 lowercase hex", "config init", "256", "2147483647",
                 "CONFIGURATION_CONFLICT", "before"):
        check(word in text, f"{env.label}: help names {word}")
    root = env.root()
    base = env.args(root, "read")
    flag = "--configuration-profiles"
    for label, args in [
        ("missing once", base[:-1]),
        ("duplicate once", base + ["--once"]),
        ("duplicate mode", base + [flag]),
        ("unknown grant", env.args(root, "admin")),
        ("relative root", env.args("relative", "read")),
        ("extra", base + ["x"]),
        ("appearance after", base + ["--configuration"]),
        ("appearance before", ["workflow", "serve", "--configuration", *base[2:]]),
        ("catalog after", base + ["--catalog"]),
        ("catalog before", ["workflow", "serve", "--catalog", *base[2:]]),
        ("runtime before", ["workflow", "serve", "--runtime", "1", *base[2:]]),
        ("missing root", ["workflow", "serve", flag, "--allow", "read", "--once"]),
        ("missing grant", ["workflow", "serve", flag, "--profile-dir", str(root), "--once"]),
    ]:
        proc = subprocess.Popen([env.bin, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=env.env, cwd=env.base)
        try:
            proc.wait(timeout=30)  # refusal must not wait for stdin
        except subprocess.TimeoutExpired:
            proc.kill()
        out, _ = proc.communicate()
        check(proc.returncode == 2 and not out, f"{env.label}: {label} exits 2", f"rc={proc.returncode}")
    check(index(root) is None, f"{env.label}: refusals touch no store")


def suite_sequence(env):
    root = env.root()
    check(call(env, root, "read", READ_BODY) == (200, success("configuration", "default", 0, ["default"])),
          f"{env.label}: bootstrap read")
    check(index(root) is None, f"{env.label}: read publishes nothing")
    res = env.cli("config", "set", "run_store", "kept runs", "--expected-revision", "1",
                  "--profile-dir", root, "--profile", "default")
    check(res.returncode == 0, f"{env.label}: set default", res.stdout + res.stderr)
    (root / "default" / "sentinel").write_bytes(b"synthetic data\n")
    seed(root, 11)

    both = ["default", "other"]
    got = call(env, root, "create-profile", body_of("create-profile", 11, "default", "other"))
    check(got == (200, success(MUTATION["create-profile"], "default", 12, both)), f"{env.label}: create", repr(got))
    other_root = store_root(root, "other")
    check(other_root is not None and other_root != root, f"{env.label}: fresh generation")
    check(sorted(p.name for p in (other_root / "other").iterdir()) == ["settings"],
          f"{env.label}: new store holds settings only")
    check((other_root / "other" / "settings").read_bytes() == b"format=1\nrevision=1\n",
          f"{env.label}: inherited settings are defaults")
    got = call(env, root, "switch-profile", body_of("switch-profile", 12, "default", "other"))
    check(got == (200, success(MUTATION["switch-profile"], "other", 13, both)), f"{env.label}: switch", repr(got))
    got = call(env, root, "read", READ_BODY)
    check(got == (200, success("configuration", "other", 13, both)), f"{env.label}: reopened selection", repr(got))
    res = env.cli("config", "set", "artifact_root", "other out", "--expected-revision", "1",
                  "--profile-dir", other_root, "--profile", "other")
    check(res.returncode == 0, f"{env.label}: set other", res.stdout + res.stderr)
    got = call(env, root, "switch-profile", body_of("switch-profile", 13, "other", "default"))
    check(got == (200, success(MUTATION["switch-profile"], "default", 14, both)),
          f"{env.label}: switch back", repr(got))
    check((root / "default" / "settings").read_bytes() == b"format=1\nrevision=2\nrun_store=kept runs\n",
          f"{env.label}: original settings kept")
    check((root / "default" / "sentinel").read_bytes() == b"synthetic data\n", f"{env.label}: data kept")
    check((other_root / "other" / "settings").read_bytes() == b"format=1\nrevision=2\nartifact_root=other out\n",
          f"{env.label}: separate settings revision")
    check(show(env, root, "default") is not None and show(env, other_root, "other") is not None,
          f"{env.label}: both reopen through localconfig")

    # Each fence alone, then the rule refusals. Nothing changes.
    before = index(root)
    for label, grant, body, code in [
        ("stale revision", "switch-profile", body_of("switch-profile", 13, "default", "other"), "CONFIGURATION_CONFLICT"),
        ("stale name", "switch-profile", body_of("switch-profile", 14, "other", "other"), "CONFIGURATION_CONFLICT"),
        ("duplicate", "create-profile", body_of("create-profile", 14, "default", "other"), "INVALID_CONFIGURATION"),
        ("missing switch", "switch-profile", body_of("switch-profile", 14, "default", "gone"), "INVALID_CONFIGURATION"),
        ("missing removal", "remove-profile", body_of("remove-profile", 14, "default", "gone"), "INVALID_CONFIGURATION"),
        ("active removal", "remove-profile", body_of("remove-profile", 14, "default", "default"), "INVALID_CONFIGURATION"),
        ("invalid name", "create-profile", body_of("create-profile", 14, "default", "../x"), "INVALID_CONFIGURATION"),
        ("long name", "create-profile", body_of("create-profile", 14, "default", "a" * 33), "INVALID_CONFIGURATION"),
        ("negative", "switch-profile", body_of("switch-profile", -1, "default", "other"), "INVALID_CONFIGURATION"),
    ]:
        status, doc = call(env, root, grant, body)
        check(status == 200 and error_code(doc) == code and doc.get("data") is None,
              f"{env.label}: {label}", f"{status} {doc}")
        check(str(root) not in json.dumps(doc), f"{env.label}: {label} leaks no path")
        check(index(root) == before, f"{env.label}: {label} publishes nothing")
    status, doc = call(env, root, "switch-profile", body_of("switch-profile", 2147483648, "default", "other"))
    check(error_code(doc) == "COERCION" and index(root) == before, f"{env.label}: Int overflow", f"{status} {doc}")

    got = call(env, root, "switch-profile", body_of("switch-profile", 14, "default", "default", "{ revision }"))
    check(got == (200, {"data": {MUTATION["switch-profile"]: {"revision": 15}}}),
          f"{env.label}: same name advances", repr(got))

    (other_root / "other" / "sentinel").write_bytes(b"old data\n")
    got = call(env, root, "remove-profile", body_of("remove-profile", 15, "default", "other"))
    check(got == (200, success(MUTATION["remove-profile"], "default", 16, ["default"])),
          f"{env.label}: remove", repr(got))
    check((other_root / "other" / "sentinel").read_bytes() == b"old data\n", f"{env.label}: removal keeps files")
    got = call(env, root, "create-profile", body_of("create-profile", 16, "default", "other"))
    check(got == (200, success(MUTATION["create-profile"], "default", 17, both)), f"{env.label}: recreate", repr(got))
    again = store_root(root, "other")
    check(again != other_root, f"{env.label}: recreation is a new generation")
    check((again / "other" / "settings").read_bytes() == b"format=1\nrevision=1\n",
          f"{env.label}: recreation has defaults")
    check((other_root / "other" / "sentinel").read_bytes() == b"old data\n", f"{env.label}: old data untouched")

    seed(root, 2147483646)
    got = call(env, root, "switch-profile", body_of("switch-profile", 2147483646, "default", "default", "{ revision }"))
    check(got == (200, {"data": {MUTATION["switch-profile"]: {"revision": 2147483647}}}),
          f"{env.label}: final increment", repr(got))
    status, doc = call(env, root, "switch-profile",
                       body_of("switch-profile", 2147483647, "default", "default"))
    check(error_code(doc) == "INVALID_CONFIGURATION", f"{env.label}: exhaustion", f"{status} {doc}")


def suite_capacity(env):
    root = env.root()
    lines = ["format=noko-profiles-1", "revision=5", "active=default", "profile=default 0000000000000000"]
    for i in range(1, 255):
        parent = mkpriv(root / f".g-{i:016x}")
        store = mkpriv(parent / f"p{i:03d}")
        write_private(store / "settings", b"format=1\nrevision=1\n")
        lines.append(f"profile=p{i:03d} {i:016x}")
    write_private(root / ".profiles", ("\n".join(lines) + "\n").encode())
    status, doc = call(env, root, "create-profile", body_of("create-profile", 5, "default", "zz"))
    names = doc["data"][MUTATION["create-profile"]]["profiles"] if status == 200 and doc.get("data") else []
    check(len(names) == 256 and names == sorted(names), f"{env.label}: 255 to 256", f"{status} {len(names)}")
    before = index(root)
    status, doc = call(env, root, "create-profile", body_of("create-profile", 6, "default", "zzz"))
    check(error_code(doc) == "INVALID_CONFIGURATION" and index(root) == before,
          f"{env.label}: 257 refused", f"{status} {doc}")


def suite_boundary(env):
    root = env.root()
    seed(root, 3)
    before = index(root)
    good = body_of("create-profile", 3, "default", "other")

    def refused(label, grant, body, statuses, headers=None, code=None):
        server = Server(env, root, grant)
        status, doc = server.request(body, headers(server) if headers else None)
        check(status in statuses and (doc is None or doc.get("data") is None),
              f"{env.label}: {label} refused", f"{status} {doc}")
        if code:
            check(error_code(doc) == code, f"{env.label}: {label} code", f"{doc}")
        check(index(root) == before, f"{env.label}: {label} publishes nothing")
        check(not list(root.glob(".g-*")), f"{env.label}: {label} creates no store")

    for grant in ("read", "switch-profile", "remove-profile"):
        refused(f"{grant} grant on create", grant, good, (200,))
    refused("create grant on query", "create-profile", READ_BODY, (200,))
    refused("bad token", "create-profile", good, (401,),
            lambda s: [("Host", s.authority), ("Authorization", "Bearer " + "f" * 64),
                       ("Content-Type", "application/json")])
    refused("wrong host", "create-profile", good, (401,),
            lambda s: [("Host", f"localhost:{s.port}"), *s.headers()[1:]])
    refused("host without port", "create-profile", good, (401,),
            lambda s: [("Host", "127.0.0.1"), *s.headers()[1:]])
    refused("repeated host", "create-profile", good, (400, 401),
            lambda s: [s.headers()[0], *s.headers()])
    refused("repeated authorization", "create-profile", good, (400, 401),
            lambda s: [s.headers()[1], *s.headers()])
    refused("foreign origin", "create-profile", good, (401,),
            lambda s: [("Origin", "http://evil.example"), *s.headers()])
    refused("repeated origin", "create-profile", good, (400, 401),
            lambda s: [("Origin", f"http://{s.authority}")] * 2 + s.headers())
    refused("malformed json", "create-profile", good[:-1], (200, 400))
    refused("batch", "create-profile", f"[{good}]", (200, 400))
    refused("duplicate key", "create-profile", good[:-1] + ', "variables": null}', (200, 400))
    refused("malformed graphql", "create-profile", json.dumps({"query": "mutation {"}), (200,))
    refused("oversized body", "create-profile", json.dumps({"query": "x" * 33000}), (413,))
    refused("oversized document", "create-profile",
            json.dumps({"query": "{ configuration { profile } }" + " " * 8200}), (200, 413),
            code="RESOURCE_LIMIT")
    literal = 'createProfileConfiguration(input: {expectedRevision: 3, expectedProfile: "default", name: "%s"})'
    refused("two aliases", "create-profile", json.dumps({"query": "mutation { a: %s { revision } b: %s { revision } }"
            % (literal % "one", literal % "two")}), (200,))
    refused("valid then invalid field", "create-profile", json.dumps({"query": "mutation { %s { revision } nope }"
            % (literal % "one")}), (200,))
    # One document naming the fields of two grants. The granted field comes first.
    remove = 'removeProfileConfiguration(input: {expectedRevision: 3, expectedProfile: "default", name: "one"})'
    refused("mixed grant fields", "create-profile", json.dumps({"query": "mutation { %s { revision } %s { revision } }"
            % (literal % "one", remove)}), (200,))
    refused("unknown selection", "create-profile",
            body_of("create-profile", 3, "default", "other", "{ revision path }"), (200,))

    got = Server(env, root, "create-profile")
    status, doc = got.request(good, [("Origin", f"http://{got.authority}"), *got.headers()])
    check(status == 200 and doc.get("data") is not None and index(root) != before,
          f"{env.label}: authorized positive control", f"{status} {doc}")


def suite_storage(env):
    bare = env.root(init=False)
    status, doc = call(env, bare, "read", READ_BODY)
    check(error_code(doc) == "CONFIGURATION_IO_FAILURE", f"{env.label}: missing default", f"{status} {doc}")
    check(not list(bare.iterdir()), f"{env.label}: missing default creates nothing")

    root = env.root()
    write_private(root / ".profiles", b"garbage\n")
    for grant, body in [("read", READ_BODY), ("create-profile", body_of("create-profile", 0, "default", "x"))]:
        status, doc = call(env, root, grant, body)
        check(error_code(doc) == "CONFIGURATION_IO_FAILURE", f"{env.label}: corrupt index {grant}", f"{doc}")
    check(index(root) == b"garbage\n", f"{env.label}: corrupt index preserved")

    root = env.root()
    write_private(root / "default" / "settings", b"garbage\n")
    status, doc = call(env, root, "create-profile", body_of("create-profile", 0, "default", "x"))
    check(error_code(doc) == "CONFIGURATION_IO_FAILURE" and index(root) is None,
          f"{env.label}: corrupt settings", f"{doc}")

    # A ROOT that is no longer private is refused before any decision.
    root = env.root()
    seed(root, 1)
    before = index(root)
    os.chmod(root, 0o500)
    status, doc = call(env, root, "switch-profile", body_of("switch-profile", 1, "default", "default"))
    os.chmod(root, 0o700)
    check(error_code(doc) == "CONFIGURATION_IO_FAILURE" and index(root) == before,
          f"{env.label}: unsafe root mode", f"{doc}")

    # A real publication failure in the built binary. An immutable index still
    # loads, but the kernel refuses the final rename over it.
    root = env.root()
    seed(root, 1)
    before = index(root)
    os.chflags(root / ".profiles", stat.UF_IMMUTABLE)
    try:
        status, doc = call(env, root, "switch-profile", body_of("switch-profile", 1, "default", "default"))
        check(status == 200 and error_code(doc) == "CONFIGURATION_IO_FAILURE" and doc.get("data") is None,
              f"{env.label}: failed publication", f"{status} {doc}")
        check(index(root) == before, f"{env.label}: failed publication keeps the index")
        check(not list(root.glob(".profiles.*")), f"{env.label}: failed publication removes its stage")
    finally:
        os.chflags(root / ".profiles", 0)
    got = call(env, root, "switch-profile", body_of("switch-profile", 1, "default", "default", "{ revision }"))
    check(got == (200, {"data": {MUTATION["switch-profile"]: {"revision": 2}}}),
          f"{env.label}: publication recovers", repr(got))


def suite_contention(env):
    root = env.root()
    seed(root, 1)
    for i, name in enumerate(("left", "right")):
        status, doc = call(env, root, "create-profile", body_of("create-profile", 1 + i, "default", name))
        check(status == 200 and doc.get("data") is not None, f"{env.label}: create {name}", f"{doc}")

    servers = [Server(env, root, "switch-profile") for _ in range(2)]
    results = [None, None]

    def race(i, name):
        results[i] = servers[i].request(body_of("switch-profile", 3, "default", name))

    threads = [threading.Thread(target=race, args=(i, n)) for i, n in enumerate(("left", "right"))]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=90)
    docs = [r[1] for r in results if r]
    wins = [d for d in docs if d.get("data")]
    losses = [d for d in docs if error_code(d) == "CONFIGURATION_CONFLICT"]
    check(len(wins) == 1 and len(losses) == 1, f"{env.label}: one winner", f"{results}")

    before = index(root)
    for held in (root, root / "default"):
        fd = os.open(held, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            status, doc = call(env, root, "read", READ_BODY)
            check(error_code(doc) == "CONFIGURATION_UNAVAILABLE", f"{env.label}: bounded busy {held.name}", f"{doc}")
        finally:
            os.close(fd)
    check(index(root) == before, f"{env.label}: busy publishes nothing")


def main():
    binaries = [str(pathlib.Path(p).resolve()) for p in sys.argv[1:]]
    if not binaries or not all(os.access(b, os.X_OK) for b in binaries):
        sys.exit("need at least one built noko executable")
    found = subprocess.run([sys.executable, "-B", str(REPO / "scripts" / "odin_paths.py")],
                           capture_output=True, text=True, check=True, timeout=60)
    base = pathlib.Path(found.stdout.rstrip("\n"))
    if not base.is_absolute():
        sys.exit("no build root")
    base.mkdir(parents=True, exist_ok=True)
    run = pathlib.Path(tempfile.mkdtemp(prefix="run.", dir=base))
    try:
        for number, binary in enumerate(binaries):
            env = Env(run, binary, f"cli{number}")
            for suite in (suite_arguments, suite_sequence, suite_capacity, suite_boundary,
                          suite_storage, suite_contention):
                suite(env)
    finally:
        shutil.rmtree(run, ignore_errors=True)
    print(f"checked={checked} failures={len(failures)}")
    sys.exit(1 if failures or checked == 0 else 0)


main()
