"""Real-binary acceptance of managed loopback grants.

Usage: check.py DEBUG_NOKO SPEED_NOKO DEBUG_DRIVER SPEED_DRIVER

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch.
Every instance, key, catalog and run store is synthetic and freshly made. The
only network use is loopback. Every child process is bounded and reaped here.
The driver binaries are built with -define:SERVICEKEY_DRIVER=true and only
they honor NOKO_SERVICEKEY_CUT.
"""
import atexit
from contextlib import closing
import fcntl
import hashlib
import json
import os
import re
from pathlib import Path
import secrets
import select
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
if len(sys.argv) != 5:
    sys.exit(__doc__)

run_dir(ROOT)  # refuse a foreign RAVEN_RUN_DIR


def private_run_dir():
    """Resolve the inherited build root before giving programs a private HOME."""
    root = subprocess.run([sys.executable, "-B", str(ROOT / "scripts" / "odin_paths.py")], check=True,
                          cwd=ROOT, stdout=subprocess.PIPE, stdin=subprocess.DEVNULL,
                          timeout=60).stdout.decode().strip()
    path = Path(tempfile.mkdtemp(prefix="run.", dir=root)).resolve()
    os.chmod(path, 0o700)
    atexit.register(shutil.rmtree, path, True)
    return path


RUN = private_run_dir()
HOME = RUN / "no-home"
HOME.mkdir(mode=0o700)
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
FAILURES = []
CHECKED = [0]
TOKENS = []  # every issued token, searched for in every stream and store at the end
STREAMS = []
KEY_DIRS = []
DELIVERY_FILES = set()
VERIFIERS = set()
WORKFLOW = {
    "format": "noko-local-v1", "id": "demo", "entryStepId": "s",
    "nodes": [{"id": "n", "kind": "literal", "text": "synthetic"}], "steps": [{"id": "s", "nodeId": "n"}],
    "transitions": [],
}
LIST = "{ catalogList { bytes } }"
STATUS = "{ sessionStatus { sessionId revision terminal { cause } } }"


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def cli(binary, args, env=None, timeout=60):
    p = subprocess.run([str(binary), *map(str, args)], stdin=subprocess.DEVNULL, capture_output=True,
                       env=env or ENV, cwd=RUN, timeout=timeout)
    STREAMS.extend((p.stdout, p.stderr))
    for stream in (p.stdout, p.stderr):
        try:
            STREAMS.extend(decoded_strings(json.loads(stream)))
        except (ValueError, UnicodeError):
            pass
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def private_dir(parent, name):
    path = parent / name
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


class Instance:
    """One synthetic service instance with its key and delivery directories."""

    def __init__(self, binary, parent, name):
        self.binary = binary
        base = private_dir(parent, name)
        self.keys = private_dir(base, "keys")
        self.out = private_dir(base, "out")
        self.id = secrets.token_hex(16)
        self.count = 0
        KEY_DIRS.append(self.keys)

    def args(self, generation, scopes):
        out = ["--keys", self.keys, "--instance", self.id, "--generation", generation]
        for scope in scopes:
            out += ["--scope", scope]
        return out

    def sink(self):
        self.count += 1
        path = self.out / f"token{self.count}"
        DELIVERY_FILES.add(path)
        return path

    def issue(self, generation, scopes, ttl=300, binary=None, env=None):
        out = self.sink()
        code, text, err = cli(binary or self.binary,
                              ["service", "key", "issue", *self.args(generation, scopes), "--ttl", ttl, "--out", out], env)
        token = None
        if out.exists():
            data = out.read_bytes()
            check(out.stat().st_mode & 0o7777 == 0o600, "delivery mode is 0600")
            if len(data) == 69 and data.endswith(b"\n"):
                token = data[:-1].decode()
                TOKENS.append(token)
        return code, text.strip(), err, token

    def grant(self, generation, scopes, ttl=300):
        code, ident, err, token = self.issue(generation, scopes, ttl)
        check(code == 0 and len(ident) == 32 and token is not None and err == "", f"issue exit {code}")
        return ident, token

    def inspect(self, ident):
        code, text, err = cli(self.binary, ["service", "key", "inspect", "--keys", self.keys, "--id", ident])
        if code != 0:
            return None
        info = json.loads(text)
        STREAMS.extend(decoded_strings(info))
        check(sorted(info) == ["expiresAt", "generation", "id", "instance", "issuedAt", "scopes", "state"],
              "inspect has exactly seven public fields")
        return info

    def revoke(self, ident):
        return cli(self.binary, ["service", "key", "revoke", "--keys", self.keys, "--id", ident])

    def rows(self):
        """Read the synthetic database directly, after the writer has exited."""
        db = sqlite3.connect(self.keys / "keys.db")
        try:
            return [(r[0].lower(), r[1], r[2]) for r in db.execute("SELECT hex(id), active, revoked FROM grants")]
        finally:
            db.close()


def read_db(path):
    return closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True))


def snapshot(inst):
    with read_db(inst.keys / "keys.db") as db:
        meta, = db.execute("SELECT * FROM meta").fetchall()
        grants = db.execute("SELECT * FROM grants ORDER BY id").fetchall()
    VERIFIERS.update(grant[1] for grant in grants if isinstance(grant[1], bytes) and len(grant[1]) == 32)
    return meta, grants


def projections(snapshot_data):
    meta, grants = snapshot_data
    scope_order = ("catalog.read", "catalog.source", "catalog.author", "catalog.delete", "session.status")
    return [
        dict(id=ident.hex(), instance=instance.hex(), generation=str(int.from_bytes(generation, "big")),
             scopes=[name for bit, name in enumerate(scope_order) if scopes & (1 << bit)],
             issuedAt=issued, expiresAt=expires,
             state="revoked" if revoked else "expired" if expires <= meta[5] else "active" if active else "pending")
        for ident, _, instance, generation, scopes, issued, expires, active, revoked in grants
    ]


def list_args(inst):
    return ["service", "key", "list", "--keys", inst.keys]


def matches_inventory(text, expected):
    # Exact encoding also checks field uniqueness, types, scope order and LF.
    return text == json.dumps(expected, separators=(",", ":")) + "\n"


def inventory(inst, label):
    before_meta, before_grants = snapshot(inst)
    code, text, err = cli(inst.binary, list_args(inst))
    after_meta, after_grants = snapshot(inst)
    check(before_meta[:5] == after_meta[:5] and before_grants == after_grants and before_meta[5] <= after_meta[5],
          f"{label}: only the clock floor may advance")
    expected = projections((after_meta, after_grants))
    if check(code == 0 and err == "" and matches_inventory(text, expected), f"{label}: exact inventory, exit {code}"):
        STREAMS.extend(decoded_strings(json.loads(text)))
        return expected
    return []


def managed_metadata_reopen(binary, suite):
    inst = Instance(binary, suite, "inventory")
    first, _ = inst.grant(1, ["catalog.delete", "catalog.source", "catalog.read", "catalog.author"], 600)
    second, _ = inst.grant(2**64 - 1, ["session.status"], 600)
    expected = inventory(inst, "managed metadata reopen")
    if check(len(expected) == 2 and [row["id"] for row in expected] == sorted({first, second}), "two sorted IDs"):
        check([inst.inspect(ident) for ident in sorted((first, second))] == expected, "inventory equals both inspect processes")
        valid = json.dumps(expected, separators=(",", ":")) + "\n"
        check(matches_inventory(valid, expected), "inventory oracle accepts exact output")
        check(not matches_inventory(json.dumps(expected[:-1], separators=(",", ":")) + "\n", expected),
              "inventory oracle rejects omitted row")
        leaked = [dict(expected[0], digest="synthetic"), expected[1]]
        check(not matches_inventory(json.dumps(leaked, separators=(",", ":")) + "\n", expected),
              "inventory oracle rejects additional field")

    with closing(sqlite3.connect(inst.keys / "keys.db")) as db, db:
        db.execute("UPDATE grants SET digest=? WHERE id=?", (secrets.token_bytes(32), bytes.fromhex(first)))
    code, text, err = cli(binary, list_args(inst))
    check(code == 0 and err == "" and matches_inventory(text, expected), "valid different verifier leaves exact output unchanged")

    read_end, write_end = os.pipe()
    os.close(read_end)
    try:
        child = subprocess.run([str(binary), *map(str, list_args(inst))], cwd=RUN, env=ENV, timeout=20,
                               stdin=subprocess.DEVNULL, stdout=write_end, stderr=subprocess.PIPE)
        STREAMS.append(child.stderr)
        check(child.returncode == 1, "closed inventory pipe is a write failure")
    finally:
        os.close(write_end)
    check(inventory(inst, "reopen after closed pipe") == expected, "broken pipe released the store")


class Host:
    """One managed listener. It is always killed and reaped by close()."""

    def __init__(self, binary, tail, env=None):
        self.proc = subprocess.Popen([str(binary), "workflow", "serve", *map(str, tail)], stdin=subprocess.DEVNULL,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env or ENV, cwd=RUN)
        self.port = None
        buf = b""
        deadline = time.monotonic() + 20
        while b"\n" not in buf and time.monotonic() < deadline:
            if select.select([self.proc.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
                chunk = os.read(self.proc.stdout.fileno(), 256)
                if not chunk:
                    break
                buf += chunk
        self.announced = buf
        STREAMS.append(buf)
        line = buf.decode("utf-8", "replace")
        if re.fullmatch(r"http://127\.0\.0\.1:[0-9]{1,5}/graphql\n", line):
            self.port = int(line[len("http://127.0.0.1:"):-len("/graphql\n")])

    def post(self, query, token, generation, headers=None, host=None):
        if self.port is None:
            return None, ""
        body = json.dumps({"query": query}).encode()
        if headers is None:
            headers = [("Authorization", f"Bearer {token}"), ("X-Noko-Generation", str(generation))]
        lines = ["POST /graphql HTTP/1.1", f"Host: {host or f'127.0.0.1:{self.port}'}",
                 "Content-Type: application/json", f"Content-Length: {len(body)}"]
        lines += [f"{k}: {v}" for k, v in headers]
        data = b""
        try:
            with socket.create_connection(("127.0.0.1", self.port), timeout=10) as s:
                s.sendall(("\r\n".join(lines) + "\r\n\r\n").encode() + body)
                while True:
                    chunk = s.recv(65536)
                    if not chunk:
                        break
                    data += chunk
        except OSError:
            pass
        STREAMS.append(data)
        head, _, payload = data.partition(b"\r\n\r\n")
        parts = head.split()
        status = int(parts[1]) if len(parts) > 1 else None
        try:
            STREAMS.extend(decoded_strings(json.loads(payload)))
        except (ValueError, UnicodeError):
            pass
        return status, payload.decode("utf-8", "replace")

    def disconnect(self, token, generation, complete):
        """Send a partial or whole request and close without reading."""
        if self.port is None:
            return
        body = json.dumps({"query": STATUS}).encode()
        data = (f"POST /graphql HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\nContent-Type: application/json\r\n"
                f"Authorization: Bearer {token}\r\nX-Noko-Generation: {generation}\r\n"
                f"Content-Length: {len(body)}\r\n\r\n").encode() + body
        try:
            with socket.create_connection(("127.0.0.1", self.port), timeout=10) as s:
                s.sendall(data if complete else data[:len(data) // 2])
        except OSError:
            pass

    def close(self):
        if self.proc.poll() is None:
            self.proc.kill()
        out, err = self.proc.communicate(timeout=20)
        STREAMS.append(self.announced + out + err)
        return self.proc.returncode, err.decode("utf-8", "replace")


def refused_body(status, body):
    """A denial carries no domain data."""
    try:
        value = json.loads(body)
    except ValueError:
        return False
    return status is not None and value.get("errors") and not value.get("data")


def listed(status, body):
    if status != 200:
        return None
    try:
        text = json.loads(body)["data"]["catalogList"]["bytes"]
        return [entry["id"] for entry in json.loads(text)["entries"]]
    except (ValueError, KeyError, TypeError):
        return None


def operator_checks(binary, suite):
    for tail in (["service", "key"], ["service", "key", "issue"], ["service", "key", "inspect"],
                 ["service", "key", "revoke"], ["workflow", "serve", "--managed"],
                 ["workflow", "serve", "--managed", "catalog"], ["workflow", "serve", "--managed", "runtime"]):
        code, out, err = cli(binary, [*tail, "--help"])
        check(code == 0 and out.startswith("usage: noko ") and err == "", f"{tail} --help exit {code}")

    inst = Instance(binary, suite, "operator")
    ident, token = inst.grant(1, ["catalog.read", "catalog.source"])
    info = inst.inspect(ident)
    check(info is not None and info["state"] == "active" and info["instance"] == inst.id and info["id"] == ident
          and info["generation"] == "1" and info["scopes"] == ["catalog.read", "catalog.source"]
          and info["expiresAt"] - info["issuedAt"] == 300, "inspect facts")
    check(os.listdir(inst.keys) == ["keys.db"], "only the database remains")
    check((inst.keys / "keys.db").stat().st_mode & 0o7777 == 0o600, "database mode")

    code, out, err = inst.revoke(ident)
    check(code == 0 and out == ident + "\n" and err == "", f"revoke exit {code}")
    check(inst.inspect(ident)["state"] == "revoked", "revoked state")
    code, out, err = inst.revoke(ident)
    check(code == 1 and out == "" and err.startswith("noko: service key: refused"), "repeat revoke is refused")
    code, out, _ = inst.revoke("0" * 32)
    check(code == 1 and out == "", "unknown revoke is refused")

    before = len(inst.rows())
    existing = inst.out / "token1"
    kept = existing.read_bytes()
    bad_dir = inst.out.parent / "open-out"
    bad_dir.mkdir()
    os.chmod(bad_dir, 0o755)
    for sink in (existing, inst.keys / "token", bad_dir / "token", inst.out / "absent" / "token"):
        code, out, err = cli(binary, ["service", "key", "issue", *inst.args(1, ["catalog.read"]), "--ttl", 60,
                                      "--out", sink])
        check(code == 1 and out == "" and err == "noko: service key: unsafe path\n", f"sink {sink.name}: {code}")
    check(existing.read_bytes() == kept and len(inst.rows()) == before, "refused sinks changed nothing")

    absent = suite / "never"
    code, out, _ = cli(binary, ["service", "key", "issue", "--keys", absent, "--instance", inst.id, "--generation", 1,
                                "--scope", "catalog.source", "--ttl", 60, "--out", suite / "never-token"])
    check(code == 2 and out == "" and not absent.exists(), "source without read is usage")

    # Two issuers at once never share an id and never lose a record.
    procs = []
    ids = []
    try:
        for _ in range(2):
            out = inst.sink()
            procs.append((out, subprocess.Popen(
                [str(binary), "service", "key", "issue", *map(str, inst.args(1, ["catalog.read"])), "--ttl", "60",
                 "--out", str(out)], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                env=ENV, cwd=RUN)))
        for out, proc in procs:
            stdout, stderr = proc.communicate(timeout=60)
            STREAMS.extend((stdout, stderr))
            check(proc.returncode == 0, f"competing issuer exit {proc.returncode}")
            ids.append(stdout.decode().strip())
            if out.exists():
                TOKENS.append(out.read_bytes()[:-1].decode())
    finally:
        for _, proc in procs:
            if proc.poll() is None:
                proc.kill()
                stdout, stderr = proc.communicate(timeout=20)
                STREAMS.extend((stdout, stderr))
    check(len(set(ids)) == 2 and len(inst.rows()) == before + 2, "competing issuers")

    broken = Instance(binary, suite, "corrupt")
    broken_id, _ = broken.grant(1, ["catalog.read"])
    snapshot(broken)
    (broken.keys / "keys.db").write_bytes(b"not a database" * 64)
    code, out, err = cli(binary, ["service", "key", "inspect", "--keys", broken.keys, "--id", broken_id])
    check(code == 1 and out == "" and err.startswith("noko: service key: "), "corrupt database is refused")


def crash_checks(binary, driver, suite):
    expected = {
        "before-pending": (0, False, None),
        "after-pending": (1, False, "pending"),
        "before-activate": (1, True, "pending"),
        "after-activate": (1, True, "active"),
    }
    for cut, (records, delivered, state) in expected.items():
        inst = Instance(binary, suite, f"cut-{cut}")
        code, _, _, token = inst.issue(1, ["catalog.read"], binary=driver, env={**ENV, "NOKO_SERVICEKEY_CUT": cut})
        rows = inst.rows()
        result = inventory(inst, f"{cut} inventory")
        check(len(result) == records and all(entry["state"] == state for entry in result),
              f"{cut}: inventory state")
        check(code == 87, f"{cut}: exit {code}")
        check(len(rows) == records and (token is not None) == delivered, f"{cut}: {len(rows)} rows, delivery {token is not None}")
        if state and rows:
            info = inst.inspect(rows[0][0])
            check(info is not None and info["state"] == state, f"{cut}: state")
    for cut, state in (("before-revoke", "active"), ("after-revoke", "revoked")):
        inst = Instance(binary, suite, f"cut-{cut}")
        ident, _ = inst.grant(1, ["catalog.read"])
        code, out, _ = cli(driver, ["service", "key", "revoke", "--keys", inst.keys, "--id", ident],
                           {**ENV, "NOKO_SERVICEKEY_CUT": cut})
        check(code == 87 and out == "", f"{cut}: exit {code}")
        result = inventory(inst, f"{cut} inventory")
        check(len(result) == 1 and result[0]["state"] == state, f"{cut}: inventory state")
        info = inst.inspect(ident)
        check(info is not None and info["state"] == state, f"{cut}: state")


def make_catalog(binary, suite):
    base = private_dir(suite, "catalog")
    config, store, project = (private_dir(base, name) for name in ("config", "store", "project"))
    env = {**ENV, "NOKO_CATALOG_CONFIG": str(config), "NOKO_CATALOG_STORE": str(store),
           "NOKO_CATALOG_PROJECT": str(project)}
    for name in ("demo", "other"):
        path = project / f"{name}.json"
        path.write_text(json.dumps({**WORKFLOW, "id": name}))
        os.chmod(path, 0o600)
    code, _, err = cli(binary, ["workflow", "catalog", "init"], env)
    check(code == 0, f"catalog init {code}")
    heads = {}
    for name in ("demo", "other"):
        code, out, err = cli(binary, ["workflow", "catalog", "import", name, f"{name}.json", "--request",
                                      secrets.token_hex(16), "--reason", "synthetic"], env)
        check(code == 0, f"catalog import {code}")
        heads[name] = json.loads(out)["snapshots"][0] if code == 0 else ""
    return env, heads


def catalog_checks(binary, suite):
    env, heads = make_catalog(binary, suite)
    inst = Instance(binary, suite, "catalog-keys")
    reader_id, reader = inst.grant(5, ["catalog.read"])
    _, writer = inst.grant(5, ["catalog.read", "catalog.delete"])
    # Long enough for a launch and two requests on a slow disk.
    short_id, short = inst.grant(5, ["catalog.read"], ttl=8)
    short_from = time.monotonic()

    def remove(name):
        return (f'mutation {{ catalogDelete(id: "{name}", expected: "{heads[name]}", '
                f'request: "{secrets.token_hex(16)}", reason: "synthetic") {{ bytes }} }}')

    host = Host(binary, ["--managed", "catalog", *inst.args(5, ["catalog.read", "catalog.delete"])], env)
    try:
        check(host.port is not None, "catalog host announced")
        check(listed(*host.post(LIST, reader, 5)) == ["demo", "other"], "authorized list")
        check(listed(*host.post(LIST, short, 5)) == ["demo", "other"], "short grant lists before expiry")
        for label, result in (
            ("no token", host.post(LIST, "", 5, headers=[("X-Noko-Generation", "5")])),
            ("other bearer", host.post(LIST, "0" * 64, 5)),
            ("unknown token", host.post(LIST, "nk1_" + secrets.token_hex(32), 5)),
            ("stale generation", host.post(LIST, reader, 4)),
            ("missing generation", host.post(LIST, reader, 5, headers=[("Authorization", f"Bearer {reader}")])),
            ("duplicate bearer", host.post(LIST, reader, 5, headers=[
                ("Authorization", f"Bearer {reader}"), ("Authorization", f"Bearer {reader}"),
                ("X-Noko-Generation", "5")])),
            ("wrong host", host.post(LIST, reader, 5, host="localhost:1")),
            ("foreign origin", host.post(LIST, reader, 5, headers=[
                ("Authorization", f"Bearer {reader}"), ("X-Noko-Generation", "5"), ("Origin", "http://example.invalid")])),
        ):
            check(result[0] == 401, f"{label}: status {result[0]}")
        check(refused_body(*host.post(remove("other"), reader, 5)), "reader cannot delete")
        check(listed(*host.post(LIST, reader, 5)) == ["demo", "other"], "denied delete changed nothing")
        code, out, _ = cli(binary, ["workflow", "catalog", "versions", "other"], env)
        check(code == 0 and len(json.loads(out)["entries"]) == 1, "denied delete added no version")
        status, body = host.post(remove("other"), writer, 5)
        check(status == 200 and '"errors"' not in body and "catalogDelete" in body, f"authorized delete {status}")
        code, out, _ = cli(binary, ["workflow", "catalog", "versions", "other"], env)
        check(code == 0 and len(json.loads(out)["entries"]) == 2, "authorized delete added one version")

        code, _, _ = inst.revoke(reader_id)
        check(code == 0, "revoke from a second process")
        check(host.post(LIST, reader, 5)[0] == 401, "revoked on the live listener")
        check(listed(*host.post(LIST, writer, 5)) is not None, "another grant still works")
        time.sleep(max(0, 9.2 - (time.monotonic() - short_from)))
        check(host.post(LIST, short, 5)[0] == 401, "expired on the live listener")
        check(inst.inspect(short_id)["state"] == "expired", "expired state")

        newer_id, newer = inst.grant(6, ["catalog.read"])
        second = Host(binary, ["--managed", "catalog", *inst.args(6, ["catalog.read"])], env)
        try:
            check(listed(*second.post(LIST, newer, 6)) is not None, "newer mount serves")
            check(host.post(LIST, writer, 5)[0] == 401, "newer claim fences the old listener")
            check(second.post(LIST, writer, 6)[0] == 401, "old generation grant on the new mount")
        finally:
            second.close()
    finally:
        host.close()

    # A repeated generation and a wrong instance never mount.
    for label, args in (("repeated generation", inst.args(6, ["catalog.read"])),
                        ("wrong instance", ["--keys", inst.keys, "--instance", "0" * 32, "--generation", 9,
                                            "--scope", "catalog.read"])):
        code, out, err = cli(binary, ["workflow", "serve", "--managed", "catalog", *args], env)
        check(code == 1 and out == "" and err.startswith("noko: workflow serve: "), f"{label}: exit {code}")

    # Both directions of scope narrowing, with domain roots that do not exist.
    nowhere = {**ENV, "NOKO_CATALOG_CONFIG": str(suite / "no-config"), "NOKO_CATALOG_STORE": str(suite / "no-store")}
    _, wide = inst.grant(10, ["catalog.read", "catalog.delete"])
    host = Host(binary, ["--managed", "catalog", *inst.args(10, ["catalog.read"])], nowhere)
    try:
        check(refused_body(*host.post(remove("demo"), wide, 10)), "ceiling narrows the grant")
        check(host.post(LIST, reader, 10)[0] == 401, "revoked grant opens no root")
    finally:
        host.close()
    _, narrow = inst.grant(11, ["catalog.read"])
    host = Host(binary, ["--managed", "catalog", *inst.args(11, ["catalog.read", "catalog.delete"])], nowhere)
    try:
        check(refused_body(*host.post(remove("demo"), narrow, 11)), "grant narrows the ceiling")
    finally:
        host.close()
    # A runtime grant for a future generation never identifies on the catalog host that claims it.
    _, foreign = inst.grant(12, ["session.status"])
    host = Host(binary, ["--managed", "catalog", *inst.args(12, ["catalog.read"])], nowhere)
    try:
        check(host.port is not None, "cross-host probe announced")
        check(host.post(LIST, foreign, 12)[0] == 401, "a runtime grant is refused by the catalog host")
    finally:
        host.close()
    check(not (suite / "no-config").exists() and not (suite / "no-store").exists(), "no domain root was created")

    # The one-shot bearer mode never accepts a managed token.
    legacy = subprocess.Popen([str(binary), "workflow", "serve", "--catalog", "--once", "--read"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, cwd=RUN)
    try:
        legacy.stdin.write((secrets.token_hex(32) + "\n").encode())
        legacy.stdin.close()
        legacy.stdin = None
        ready = select.select([legacy.stdout], [], [], 20)[0]
        announcement = os.read(legacy.stdout.fileno(), 256) if ready else b""
        STREAMS.append(announcement)
        line = announcement.decode("utf-8", "replace")
        check(line.startswith("http://127.0.0.1:"), "legacy host announced")
        if line.startswith("http://127.0.0.1:"):
            probe = Host.__new__(Host)
            probe.port = int(line[len("http://127.0.0.1:"):-len("/graphql\n")])
            check(probe.post(LIST, newer, 6)[0] == 401, "legacy host refuses a managed token")
    finally:
        if legacy.poll() is None:
            legacy.kill()
        out, err = legacy.communicate(timeout=20)
        STREAMS.append(out + err)


def catalog_snapshot(env):
    """Read all logical rows including heads, versions, revisions and events."""
    with read_db(Path(env["NOKO_CATALOG_STORE"]) / "catalog.sqlite") as db:
        tables = db.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name").fetchall()
        return {name: sorted(db.execute('SELECT * FROM "' + name.replace('"', '""') + '"').fetchall(), key=repr)
                for name, in tables}


def credential_rotation_redaction(binary, suite):
    base = private_dir(suite, "rotation")
    env, heads = make_catalog(binary, base)
    inst = Instance(binary, base, "keys")
    old_id, old = inst.grant(20, ["catalog.read"])
    launch = ["--managed", "catalog", *inst.args(20, ["catalog.read", "catalog.delete"])]
    event_root, log_root = base / "no-events", base / "no-logs"
    env.update(NOKO_EVENTS_OFFLINE_ROOT=str(event_root))
    mutation = (f'mutation {{ catalogDelete(id: "other", expected: "{heads["other"]}", '
                f'request: "{secrets.token_hex(16)}", reason: "synthetic") {{ bytes }} }}')

    def deny(host, query, token, generation, label, status=None):
        before = catalog_snapshot(env)
        response = host.post(query, token, generation)
        check((status is None or response[0] == status) and refused_body(*response), label)
        check(catalog_snapshot(env) == before, f"{label}: domain rows unchanged")

    host = Host(binary, launch, env)
    try:
        before = host.post(LIST, old, 20)
        check(listed(*before) == ["demo", "other"], "rotation old grant works before issue")
        replacement_id, replacement = inst.grant(20, ["catalog.read"])
        check(replacement_id != old_id and replacement != old, "rotation issues a distinct replacement")
        check(host.post(LIST, old, 20) == before == host.post(LIST, replacement, 20), "both grants read the same catalog")
        overlap = inventory(inst, "rotation overlap")
        check({row["id"]: row["state"] for row in overlap} == {old_id: "active", replacement_id: "active"},
              "rotation lists both active grants")
        check(inst.revoke(old_id) == (0, old_id + "\n", ""), "revoke the old grant while both overlap")
        deny(host, LIST, old, 20, "old grant is denied immediately", 401)
        check(host.post(LIST, replacement, 20) == before, "replacement retains read access")
        deny(host, mutation, replacement, 20, "replacement lacks delete")
        reopened = inventory(inst, "rotation reopened operator")
        check({row["id"]: row["state"] for row in reopened} == {old_id: "revoked", replacement_id: "active"},
              "reopened operator sees the terminal revocation")
        deny(host, LIST, old, 20, "reopened operator sees old grant still denied", 401)
        check(host.post(LIST, replacement, 20) == before, "replacement reads after operator reopen")
        next_id, next_token = inst.grant(21, ["catalog.read"])
    finally:
        host.close()
    code, out, err = cli(binary, ["workflow", "serve", *launch], env, timeout=20)
    check(code == 1 and out == "" and err.startswith("noko: workflow serve: "), "closed generation cannot be mounted again")
    after = Host(binary, ["--managed", "catalog", *inst.args(21, ["catalog.read", "catalog.delete"])], env)
    try:
        for token in (old, replacement):
            deny(after, LIST, token, 20, "prior generation header denied after restart", 401)
            deny(after, LIST, token, 21, "prior grant denied with current generation header", 401)
        check(after.post(LIST, next_token, 21) == before, "only the next generation grant reads the same catalog")
        deny(after, mutation, next_token, 21, "next generation grant lacks delete")
        rows = inventory(inst, "rotation after restart")
        check({row["id"]: (row["generation"], row["state"]) for row in rows}
              == {old_id: ("20", "revoked"), replacement_id: ("20", "active"), next_id: ("21", "active")},
              "inventory keeps the fenced record and reports next generation")
    finally:
        after.close()
    check(not event_root.exists() and not log_root.exists() and not (HOME / ".noko").exists(),
          "absent event, log and implicit state sinks remain absent")


def runtime_checks(binary, suite):
    store = private_dir(suite, "runs")
    workflow = suite / "run.json"
    workflow.write_text(json.dumps(WORKFLOW))
    code, _, err = cli(binary, ["workflow", "run", "--store", store, "--run-id", 7, workflow])
    check(code == 0, f"durable run {code}")
    code, out, err = cli(binary, ["session", "status", 7, "--store", store, "--output", "json"])
    check(code == 0, f"session status {code}")
    if code != 0:
        return
    session = json.loads(out)["session"]
    want = {"sessionId": session["sessionId"], "revision": session["revision"],
            "terminal": {"cause": session["terminal"]["cause"]} if session.get("terminal") else None}
    inst = Instance(binary, suite, "runtime-keys")
    ident, token = inst.grant(2, ["session.status"])
    tail = ["--managed", "runtime", 7, "--store", store, *inst.args(2, ["session.status"])]
    host = Host(binary, tail)
    try:
        status, body = host.post(STATUS, token, 2)
        got = json.loads(body).get("data", {}) if status == 200 else {}
        check(got.get("sessionStatus") == want, f"runtime read {status}")
        check(refused_body(*host.post(LIST, token, 2)), "runtime host serves only sessionStatus")
        check(host.post(STATUS, token, 2)[0] == 200, "a fresh session per request")
        for complete in (False, True):
            host.disconnect(token, 2, complete)
            check(host.post(STATUS, token, 2)[0] == 200, f"serves after a disconnect, whole request {complete}")
        check(inst.revoke(ident)[0] == 0, "runtime revoke")
        check(host.post(STATUS, token, 2)[0] == 401, "runtime revoked on the live listener")
    finally:
        host.close()
    missing = suite / "no-runs"
    host = Host(binary, ["--managed", "runtime", 7, "--store", missing, *inst.args(3, ["session.status"])])
    try:
        check(host.post(STATUS, token, 3)[0] == 401, "denied runtime request")
    finally:
        host.close()
    check(not missing.exists(), "no run store was created")


def hardening_checks(binary, suite):
    """Busy, unsafe, foreign-schema and full stores, and usage with stdin held open."""
    inst = Instance(binary, suite, "hardening")
    ident, _ = inst.grant(1, ["catalog.read"])
    database = inst.keys / "keys.db"
    aside = inst.keys.parent / "aside"
    inspect_args = ["service", "key", "inspect", "--keys", inst.keys, "--id", ident]
    scan_args = list_args(inst)
    other_id, _ = inst.grant(2, ["catalog.read"])
    last = bytes.fromhex(max(ident, other_id))
    snapshot(inst)  # retain verifiers even while testing deliberate damage

    def refused(args, text, what):
        code, out, err = cli(binary, args)
        check(code == 1 and out == "" and err == f"noko: service key: {text}\n", f"{what}: {code}")

    def both(text, what):
        refused(inspect_args, text, what)
        refused(scan_args, text, f"{what} inventory")

    # Usage errors finish while stdin stays open and silent, and change nothing.
    before = database.read_bytes()
    for tail in (["service", "key", "inspect", "--keys", inst.keys],
                 scan_args[:-1], scan_args[:3] + [inst.keys, "--keys"],
                 scan_args[:-1] + ["relative"], scan_args + ["--keys", inst.keys], scan_args + ["--help"],
                 ["workflow", "serve", "--managed", "catalog", *inst.args(2, ["catalog.read"]), "--once"]):
        proc = subprocess.Popen([str(binary), *map(str, tail)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=ENV, cwd=RUN)
        try:
            code = proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            code = None
            proc.kill()
        out, err = proc.communicate(timeout=20)
        STREAMS.append(out + err)
        check(code == 2 and out == b"", f"usage with blocked stdin: {code}")
    check(database.read_bytes() == before, "usage errors left the store unchanged")

    held = os.open(inst.keys, os.O_RDONLY)
    try:
        fcntl.flock(held, fcntl.LOCK_EX)
        sink = inst.sink()
        refused(["service", "key", "issue", *inst.args(1, ["catalog.read"]), "--ttl", 60, "--out", sink],
                "busy", "locked issue")
        check(not sink.exists(), "locked issue delivered nothing")
        both("busy", "locked inspect")
        refused(["service", "key", "revoke", "--keys", inst.keys, "--id", ident], "busy", "locked revoke")
    finally:
        os.close(held)
    check(inst.inspect(ident)["state"] == "active", "locked revoke changed nothing")

    (inst.keys / "extra").write_bytes(b"")
    both("unsafe path", "foreign directory entry")
    (inst.keys / "extra").unlink()
    os.link(database, aside)
    both("unsafe path", "hard linked database")
    aside.unlink()
    os.rename(database, aside)
    os.symlink(aside, database)
    both("unsafe path", "symlinked database")
    database.unlink()
    os.rename(aside, database)
    check(inst.inspect(ident) is not None, "restored database is accepted")

    for path, unsafe, safe in ((inst.keys, 0o755, 0o700), (database, 0o644, 0o600)):
        path.chmod(unsafe)
        try:
            refused(scan_args, "unsafe path", "unsafe inventory permissions")
        finally:
            path.chmod(safe)
    with read_db(database) as db:
        names = [name for name, in db.execute("SELECT name FROM sqlite_master WHERE type='table'")]
        check(set(names) == {"meta", "grants"}, "undamaged grant store schema")

    database.rename(aside)
    try:
        refused(scan_args, "unavailable", "missing inventory database")
        check(not database.exists(), "inventory did not initialize the absent store")
        database.write_bytes(b"not a database" * 64)
        database.chmod(0o600)
        refused(scan_args, "corrupt store", "corrupt inventory database")
    finally:
        aside.replace(database)
    restored = database.read_bytes()
    for label, sql, args in (
        ("mixed scope family", "UPDATE grants SET scopes=17 WHERE id=?", (last,)),
        ("malformed instance blob", "UPDATE grants SET instance=x'01' WHERE id=?", (last,)),
        ("foreign instance", "UPDATE grants SET instance=randomblob(16) WHERE id=?", (last,)),
        ("zero issued", "UPDATE grants SET issued=0, expires=1 WHERE id=?", (last,)),
        ("overlong TTL", "UPDATE grants SET expires=issued+86401 WHERE id=?", (last,)),
        ("issued beyond stored floor", "UPDATE meta SET floor=0", ()),
        ("inconsistent host", "UPDATE meta SET host=1", ()),
    ):
        try:
            with closing(sqlite3.connect(database)) as db, db:
                db.execute("PRAGMA ignore_check_constraints=ON")
                db.execute(sql, args)
            refused(scan_args, "corrupt store", label)
        finally:
            database.write_bytes(restored)
        check(len(inventory(inst, "inventory after restoring corruption")) == 2, "reopen sees the restored snapshot")
        restored = database.read_bytes()

    # Bypass table constraints to verify that inventory validates decoded rows
    # independently. Each temporary schema retains the columns begin reads.
    for label, statements in (
        ("extra meta row", ("CREATE TABLE meta_copy AS SELECT * FROM meta", "DROP TABLE meta",
                            "ALTER TABLE meta_copy RENAME TO meta", "INSERT INTO meta SELECT * FROM meta")),
        ("duplicate digest", ("CREATE TABLE grants_copy AS SELECT * FROM grants", "DROP TABLE grants",
                              "ALTER TABLE grants_copy RENAME TO grants",
                              "UPDATE grants SET digest=(SELECT digest FROM grants ORDER BY id LIMIT 1)")),
        ("duplicate id", ("CREATE TABLE grants_copy AS SELECT * FROM grants", "DROP TABLE grants",
                          "ALTER TABLE grants_copy RENAME TO grants",
                          "UPDATE grants SET id=(SELECT id FROM grants ORDER BY id LIMIT 1)")),
    ):
        try:
            with closing(sqlite3.connect(database)) as db, db:
                for statement in statements:
                    db.execute(statement)
            refused(scan_args, "corrupt store", label)
        finally:
            database.write_bytes(restored)
    check(len(inventory(inst, "inventory after restoring schema")) == 2, "restored schema reopens")

    # A live listener stops when its store is locked or its database is replaced.
    nowhere = {**ENV, "NOKO_CATALOG_CONFIG": str(suite / "no-config"), "NOKO_CATALOG_STORE": str(suite / "no-store")}
    for generation, fault in ((2, "locked"), (3, "replaced")):
        _, live = inst.grant(generation, ["catalog.read"])
        host = Host(binary, ["--managed", "catalog", *inst.args(generation, ["catalog.read"])], nowhere)
        held = None
        try:
            check(host.port is not None, f"{fault} store host announced")
            if fault == "locked":
                held = os.open(inst.keys, os.O_RDONLY)
                fcntl.flock(held, fcntl.LOCK_EX)
            else:
                shutil.copyfile(database, aside)
                os.chmod(aside, 0o600)
                os.replace(aside, database)
            check(host.post(LIST, live, generation)[0] == 401, f"{fault} store denies")
            try:
                host.proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                pass
            check(host.proc.poll() == 1, f"{fault} store stops the listener: {host.proc.poll()}")
        finally:
            if held is not None:
                os.close(held)
            _, err = host.close()
        check(err == "noko: workflow serve: key store unavailable\n", f"{fault} store message")

    # Capacity counts every record, including ones that can never admit.
    full = Instance(binary, suite, "capacity")
    full.grant(1, ["catalog.read"])
    db = sqlite3.connect(full.keys / "keys.db")
    try:
        columns = "digest, instance, generation, scopes, issued, expires, active, revoked"
        for label, ident_sql, digest_columns in (
            ("id", "id", "randomblob(32), " + columns.partition(", ")[2]),
            ("digest", "randomblob(16)", columns),
        ):
            try:
                with db:
                    db.execute(f"INSERT INTO grants SELECT {ident_sql}, {digest_columns} FROM grants LIMIT 1")
                check(False, f"the schema accepted a duplicate {label}")
            except sqlite3.IntegrityError:
                check(True, f"duplicate {label}")
        with db:
            db.executemany("INSERT INTO grants VALUES (?, ?, ?, ?, 1, 1, 2, 0, 1)",
                           [(secrets.token_bytes(16), secrets.token_bytes(32), bytes.fromhex(full.id),
                             (1).to_bytes(8, "big")) for _ in range(4095)])
    finally:
        db.close()
    code, out, err, delivered = full.issue(1, ["catalog.read"])
    check(code == 1 and out == "" and err == "noko: service key: refused\n" and delivered is None,
          f"record 4097: {code}")
    check(len(full.rows()) == 4096, "a full store keeps 4096 records")
    result = inventory(full, "capacity inventory")
    check(len(result) == len({row["id"] for row in result}) == 4096, "all 4096 distinct IDs returned")
    with closing(sqlite3.connect(full.keys / "keys.db")) as db, db:
        db.execute("INSERT INTO grants VALUES (randomblob(16), randomblob(32), ?, ?, 1, 1, 2, 0, 1)",
                   (bytes.fromhex(full.id), (1).to_bytes(8, "big")))
    snapshot(full)
    refused(list_args(full), "corrupt store", "injected record 4097")

    db = sqlite3.connect(database)
    try:
        with db:
            db.execute("CREATE TRIGGER foreign_object AFTER DELETE ON grants BEGIN SELECT 1; END")
    finally:
        db.close()
    both("corrupt store", "foreign schema object")


def decoded_strings(value):
    """Check actual string bytes after JSON unescaping, including nested views."""
    if isinstance(value, dict):
        for key, item in value.items():
            yield key.encode("utf-8", "surrogatepass")
            yield from decoded_strings(item)
    elif isinstance(value, list):
        for item in value:
            yield from decoded_strings(item)
    elif isinstance(value, str):
        yield value.encode("utf-8", "surrogatepass")
        if value.startswith(("{", "[")):
            try:
                inner = json.loads(value)
            except ValueError:
                return
            yield from decoded_strings(inner)


def secret_free(text, materials):
    folded = text.lower()
    return all(raw not in text and raw.hex().encode() not in folded for raw in materials)


def secret_scan():
    private_stores = []
    public_data = list(STREAMS)
    for source in RUN.rglob("*"):
        if source.is_symlink() or not source.is_file():
            continue
        data = source.read_bytes()
        if source in DELIVERY_FILES:
            if re.fullmatch(rb"nk1_[0-9a-f]{64}\n", data):
                TOKENS.append(data[:-1].decode())
                continue
            check(False, "a designated delivery had an invalid format")
        if source.parent in KEY_DIRS and source.name in ("keys.db", "keys.db-journal"):
            private_stores.append(data)
        else:
            public_data.append(data)
        if source.name == "keys.db" and source.parent in KEY_DIRS:
            try:
                with read_db(source) as db:
                    VERIFIERS.update(raw for raw, in db.execute("SELECT digest FROM grants")
                                     if isinstance(raw, bytes) and len(raw) == 32)
            except sqlite3.DatabaseError:
                # The deliberately overwritten fixture saved its verifier first.
                if source.parent.parent.name != "corrupt":
                    check(False, "could not scan a grant store")
    tokens = {token.encode() for token in TOKENS if re.fullmatch(r"nk1_[0-9a-f]{64}", token)}
    secrets_raw = {bytes.fromhex(token[4:].decode()) for token in tokens}
    VERIFIERS.update(hashlib.sha256(token).digest() for token in tokens)
    check(bool(tokens) and bool(VERIFIERS - {hashlib.sha256(token).digest() for token in tokens}),
          "scanner has delivered secrets and verifiers of undelivered grants")

    public = b"\n".join(public_data)
    store = b"\n".join(private_stores)
    check(secret_free(public, secrets_raw), "no token material in streams, projections or durable domain files")
    check(secret_free(store, secrets_raw), "no token material in private grant storage")
    check(secret_free(public, VERIFIERS), "no verifier in streams, projections or durable domain files")
    synthetic = secrets.token_bytes(32)
    for kind, material in (("raw", synthetic), ("hex", synthetic.hex().encode()), ("upper hex", synthetic.hex().upper().encode())):
        check(not secret_free(b"fixture log: " + material, {synthetic}), f"scanner rejects synthetic {kind} contamination")
    escaped = "".join(f"\\u{b:04x}" for b in synthetic.hex().encode())
    projected = b"\n".join(decoded_strings(json.loads('{"leak":"' + escaped + '"}')))
    check(not secret_free(projected, {synthetic}), "scanner rejects escaped JSON verifier")


def run_case(name, action):
    try:
        action()
    except Exception as error:
        # A malformed or leaked value must never enter an exception diagnostic.
        traceback = error.__traceback__
        while traceback.tb_next is not None:
            traceback = traceback.tb_next
        check(False, f"{name}: {type(error).__name__} at line {traceback.tb_lineno}")


for label, binary, driver in check_modes.given((("debug", sys.argv[1], sys.argv[3]), ("speed", sys.argv[2], sys.argv[4]))):
    binary, driver = Path(binary).resolve(strict=True), Path(driver).resolve(strict=True)
    suite = private_dir(RUN, label)
    for case in (operator_checks, managed_metadata_reopen, catalog_checks, credential_rotation_redaction,
                 runtime_checks, hardening_checks):
        run_case(case.__name__, lambda: case(binary, suite))
    run_case("crash_checks", lambda: crash_checks(binary, driver, suite))
run_case("secret_scan", secret_scan)

print(f"service key checks: {CHECKED[0]} checked, {len(FAILURES)} failed", flush=True)
sys.exit(1 if FAILURES else 0)
