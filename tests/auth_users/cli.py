#!/usr/bin/env python3
"""Real `noko auth` acceptance over synthetic records in private directories.

Usage: cli.py WORKDIR BINARY...   run every case against every binary
       cli.py --smoke WORKDIR BINARY   one invite and list, exit 1 on failure

Invitation values stay in memory. No assertion message, log or file written
here contains one. Standard library only.
"""
import base64
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import subprocess
import sys
import time

ORIGIN = "http://localhost:8787"
USAGE = b"Usage: noko auth <invite|users|revoke-user|revoke-key|devices|approve-device|revoke-device>\n"
OPTIONS = b"Options: --output <text|json>\n"
CONFIG_ERROR = b"noko auth: invalid configuration\n"
UNAVAILABLE = b"noko auth: passkey store unavailable\n"
MISSING = b"noko auth: passkey user or credential not found\n"
TOKEN = re.compile(r"[A-Za-z0-9_-]{43}")
EXPIRES = re.compile(r"Expires: (\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(?:\d{3}){1,3})?\+00:00")


def check(condition, label):
    if not condition:
        raise AssertionError(label)


def mkdir(path):
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def put(path, data, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists() or path.is_symlink():
        path.unlink()
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        os.write(fd, data.encode() if isinstance(data, str) else data)
        os.fchmod(fd, mode)
    finally:
        os.close(fd)


def snapshot(root):
    """Identity and content of everything below root, links not followed."""
    out = {}
    for base, dirs, files in os.walk(root):
        for name in dirs + files:
            path = Path(base) / name
            info = os.lstat(path)
            content = hashlib.sha256(path.read_bytes()).hexdigest() if stat.S_ISREG(info.st_mode) else ""
            out[str(path.relative_to(root))] = (info.st_mode, info.st_ino, info.st_mtime_ns if content else 0, content)
    return out


class Case:
    def __init__(self, binary, work, name, origin=ORIGIN):
        self.binary = binary
        self.root = mkdir(work / name)
        self.home = mkdir(self.root / "home")
        mkdir(self.root / "tmp")
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.root / "tmp")}
        if origin is not None:
            self.env["NOKO_WEB_ORIGIN"] = origin
        self.store = self.home / ".noko" / "web-auth"

    def command(self, *args):
        return [self.binary, "auth", *args]

    def run(self, *args, env=None):
        done = subprocess.run(self.command(*args), env={**self.env, **(env or {})}, cwd=self.root,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
        return done.returncode, done.stdout, done.stderr

    def expect(self, args, code, out=b"", err=b"", env=None, label=""):
        got = self.run(*args, env=env)
        # Invitation output is never part of a message.
        shown = "<redacted>" if args and args[0] == "invite" else got[1][:400]
        check(got == (code, out, err), f"{label or args}: exit {got[0]} stdout {shown!r} stderr {got[2][:400]!r}")

    def invite(self, name, origin=None):
        origin = origin or self.env["NOKO_WEB_ORIGIN"]
        before = datetime.datetime.now(datetime.timezone.utc)
        code, out, err = self.run("invite", name, env={"NOKO_WEB_ORIGIN": origin})
        after = datetime.datetime.now(datetime.timezone.utc)
        check(code == 0 and err == b"", f"invite {name!r}: exit {code} stderr {err[:400]!r}")
        lines = out.decode().split("\n")
        check(len(lines) == 3 and lines[2] == "", "invite must print two lines")
        prefix = origin + "/#invitation="
        check(lines[0].startswith(prefix), "invitation address")
        token = lines[0][len(prefix):]
        check(TOKEN.fullmatch(token) is not None, "invitation shape")
        match = EXPIRES.fullmatch(lines[1])
        check(match is not None, "expiry line shape")
        expires = datetime.datetime.fromisoformat(match.group(1)).replace(tzinfo=datetime.timezone.utc)
        ttl = datetime.timedelta(seconds=900)
        check(before + ttl - datetime.timedelta(seconds=1) <= expires <= after + ttl, "expiry is 900 seconds")
        return token

    def rows(self):
        code, out, err = self.run("users", "--output", "json")
        check(code == 0 and err == b"", f"users: exit {code} stderr {err!r}")
        return json.loads(out)["users"]

    def state(self):
        return json.loads((self.store / "credentials.json").read_text())


def digest(token):
    return base64.urlsafe_b64encode(hashlib.sha256(token.encode()).digest()).rstrip(b"=").decode()


def help_and_grammar(binary, work):
    case = Case(binary, work, "help", origin=None)
    broken = {"HOME": "relative"}
    for args in ([], [""], ["-h"], ["--help"], ["--help", "junk"]):
        case.expect(args, 0, USAGE, env=broken)
    for action in ("invite", "users", "revoke-user", "revoke-key"):
        for flag in ("-h", "--help"):
            case.expect([action, flag], 0, USAGE + (OPTIONS if action == "users" else b""), env=broken)
    for args, message in (
        (["other"], "unknown auth command"),
        (["invite"], "invalid arguments"),
        (["revoke-user"], "invalid arguments"),
        (["revoke-key"], "invalid arguments"),
        (["users", "extra"], "invalid arguments"),
        (["users", "--output"], "output must be text or json"),
        (["users", "--output", "yaml", "--help"], "output must be text or json"),
        (["users", "--output=json"], "unknown option"),
        (["invite", "a", "b"], "too many arguments"),
        (["invite", "--help", "a", "b"], "too many arguments"),
        (["invite", "--output", "json"], "unknown option"),
        (["revoke-key", "-x"], "unknown option"),
    ):
        case.expect(args, 2, err=f"noko auth: {message}\n".encode(), env=broken)
    for env in ({}, {"NOKO_WEB_ORIGIN": ""}):
        # The origin requirement comes before config admission.
        for args in (["users"], ["invite", "ada"], ["revoke-user", "ada"], ["revoke-key", "k"]):
            case.expect(args, 2, err=b"noko auth: NOKO_WEB_ORIGIN is required\n", env={**env, **broken})
    check(snapshot(case.home) == {}, "help and refusals created files")


def origins(binary, work):
    case = Case(binary, work, "origins")
    invalid = b"noko auth: passkeys require an HTTPS DNS origin or HTTP localhost, without a path\n"
    for value in ("noko.example.test", "http://noko.example.test", "https://127.0.0.1", "https://[::1]",
                  "https://a..test", "https://a.test.", "https://a.test:", "https://a.test:0", "https://a.test:65536",
                  "https://u@a.test", "https://a.test/", "https://a.test/p", "https://a.test?q", "https://a.test#f",
                  "https://a%2e.test", "https://a.test\\", "https://a.test ", "https://-a.test", "ftp://a.test"):
        for args in (["invite", "ada"], ["users"]):
            case.expect(args, 1, err=invalid, env={"NOKO_WEB_ORIGIN": value}, label=f"{args} {value!r}")
    check(snapshot(case.home) == {}, "an invalid origin created files")
    for name, origin, same, other in (
        ("local", "http://localhost:8787", "http://LOCALHOST:8787", "http://localhost:8788"),
        ("secure", "https://Noko.Example.TEST:443", "https://noko.example.test", "https://other.example.test"),
    ):
        pinned = Case(binary, work, "origin-" + name, origin=origin)
        pinned.invite("ada")
        check([row["name"] for row in pinned.rows()] == ["ada"], "listed")
        pinned.invite("ada", origin=same)
        before = snapshot(pinned.home)
        mismatch = b"noko auth: passkey store belongs to a different origin\n"
        for args in (["users"], ["invite", "bob"], ["revoke-user", "ada"], ["revoke-key", "k"]):
            pinned.expect(args, 1, err=mismatch, env={"NOKO_WEB_ORIGIN": other})
        check(snapshot(pinned.home) == before, "a mismatched origin wrote")


def listing_and_revocation(binary, work):
    case = Case(binary, work, "listing")
    case.expect(["users"], 0, b"[\n\n]\n")
    case.expect(["users", "--output", "json"], 0, b'{"users":[]}\n')
    case.expect(["users", "--output", "text"], 0)
    case.expect(["revoke-user", "ada"], 1, err=MISSING)
    case.expect(["revoke-key", "k"], 1, err=MISSING)
    check(snapshot(case.home) == {}, "reads of an absent store created files")

    names = ["zed", "Amy", "amy", "\u00e9mile", 'q"uote', "back\\slash", "ada lovelace", "n" * 100]
    tokens = [case.invite(name) for name in names]
    tokens.append(case.invite("  zed\u3000"))
    check(len(set(tokens)) == len(tokens), "tokens repeat")
    bad = b"noko auth: invalid passkey request\n"
    for name in ("", "   ", "a\tb", "a\x7fb", "a\u0085b", "n" * 101, "\u00e9" * 51):
        case.expect(["invite", name], 1, err=bad, label=f"name {name!r}")

    stored = case.state()
    check(all(digest(token) in stored["invitations"] for token in tokens), "digest correspondence")
    check(len(stored["invitations"]) == len(tokens), "invitation count")
    for path in case.root.rglob("*"):
        if path.is_file() and not path.is_symlink():
            data = path.read_bytes()
            check(not any(token.encode() in data for token in tokens), "plaintext on disk")
    check(stat.S_IMODE(os.lstat(case.store).st_mode) == 0o700, "root mode")
    check(sorted(os.listdir(case.store)) == ["credentials.json", "store.lock"], "store entries")
    for leaf in ("credentials.json", "store.lock"):
        check(stat.S_IMODE(os.lstat(case.store / leaf).st_mode) == 0o600, "file mode")

    ordered = sorted(names, key=str.encode)
    before = snapshot(case.home)
    rows = case.rows()
    check([row["name"] for row in rows] == ordered, "rows sort by name bytes")
    check(len({row["id"] for row in rows}) == len(rows), "ids are unique")

    def expect_formats(rows):
        quoted = lambda text: json.dumps(text, ensure_ascii=False)
        flag = lambda value: "true" if value else "false"
        pretty = "[\n" + ",\n".join(
            f'  {{\n    "enabled": {flag(r["enabled"])},\n    "id": "{r["id"]}",\n    "name": {quoted(r["name"])}\n  }}'
            for r in rows) + "\n]\n"
        compact = json.dumps({"users": [{k: r[k] for k in ("enabled", "id", "name")} for r in rows]},
                             separators=(",", ":"), ensure_ascii=False) + "\n"
        text = "".join(f'{r["id"]}\t{r["name"]}\t{"enabled" if r["enabled"] else "disabled"}\n' for r in rows)
        case.expect(["users"], 0, pretty.encode())
        case.expect(["users", "--output", "json"], 0, compact.encode())
        case.expect(["users", "--output", "text"], 0, text.encode())
        case.expect(["users", "--output", "json", "--output", "text"], 0, text.encode())

    expect_formats(rows)
    check(snapshot(case.home) == before, "listing wrote")

    ids = {row["name"]: row["id"] for row in rows}
    case.expect(["revoke-user", "zed"], 0)
    after = snapshot(case.home)
    case.expect(["revoke-user", "zed"], 0)
    case.expect(["revoke-user", "Zed"], 1, err=MISSING)
    case.expect(["revoke-user", "zed "], 1, err=MISSING)
    case.expect(["invite", "zed"], 1, err=b"noko auth: passkey user is disabled\n")
    case.expect(["revoke-key", "unknown"], 1, err=MISSING)
    check(snapshot(case.home) == after, "a repeat or refusal wrote")
    rows = case.rows()
    check({row["name"]: row["enabled"] for row in rows} == {name: name != "zed" for name in names}, "peers changed")
    check({row["name"]: row["id"] for row in rows} == ids, "ids changed")
    remaining = case.state()["invitations"]
    check(all(entry["userId"] != ids["zed"] for entry in remaining.values()), "disabled user keeps invitations")
    check(len(remaining) == len(names) - 1, "peer invitations changed")
    expect_formats(rows)

    other = Case(binary, work, "listing-other")
    other.invite("zed")
    check(other.rows()[0]["enabled"] and other.rows()[0]["id"] != ids["zed"], "roots are independent")


def fixture(users, invitations=None, origin=ORIGIN, version=2):
    state = {"version": version, "origin": origin, "users": users}
    if invitations is not None:
        state["invitations"] = invitations
    return json.dumps(state)


def user(number, name, credentials=None):
    return {"id": f"00000000-0000-4000-8000-{number:012d}", "name": name, "enabled": True,
            "credentials": credentials or []}


def seed(case, text):
    case.store.parent.mkdir(mode=0o700, exist_ok=True)
    if not case.store.exists():
        mkdir(case.store)
    put(case.store / "credentials.json", text)


def stored_records(binary, work):
    case = Case(binary, work, "stored")
    owner = user(1, "ada")["id"]
    expired, live = digest("synthetic-expired"), digest("synthetic-live")
    seed(case, fixture([user(1, "ada"), user(2, "bob")], {
        expired: {"userId": owner, "expiresAt": "2000-01-01T00:00:00Z"},
        live: {"userId": owner, "expiresAt": "2200-01-01T00:00:00.500Z"},
    }))
    before = snapshot(case.home)
    check([row["name"] for row in case.rows()] == ["ada", "bob"], "fixture rows")
    case.expect(["revoke-key", "anything"], 1, err=MISSING)
    check(snapshot(case.home) == before, "a read pruned or wrote")
    case.invite("bob")
    invitations = case.state()["invitations"]
    check(expired not in invitations and live in invitations and len(invitations) == 2, "pruning on insert")
    check(invitations[live]["expiresAt"] == "2200-01-01T00:00:00.500Z", "stored time changed")
    case.expect(["revoke-user", "ada"], 0)
    case.expect(["revoke-user", "ada"], 0)
    check(live not in case.state()["invitations"] and len(case.state()["invitations"]) == 1, "targeted removal")
    check({row["name"]: row["enabled"] for row in case.rows()} == {"ada": False, "bob": True}, "fixture peer changed")

    refused = Case(binary, work, "credential")
    # An inert entry. It is not a usable passkey and proves refusal only.
    seed(refused, fixture([user(1, "ada", [{"id": "inert"}]), user(2, "bob")]))
    before = snapshot(refused.home)
    for args in (["invite", "bob"], ["invite", "eve"], ["users"], ["revoke-user", "bob"], ["revoke-key", "inert"]):
        refused.expect(args, 1, err=UNAVAILABLE)
    check(snapshot(refused.home) == before, "a refused store changed")

    unsafe = Case(binary, work, "unsafe")
    good = fixture([user(1, "ada")])
    every = (["invite", "ada"], ["users"], ["revoke-user", "ada"], ["revoke-key", "k"])

    def refuse(label):
        before = snapshot(unsafe.root)
        for args in every:
            unsafe.expect(args, 1, err=UNAVAILABLE, label=f"{label} {args}")
        check(snapshot(unsafe.root) == before, f"{label} changed files")

    legacy = user(1, "ada")
    legacy["handle"] = "old"
    for label, text in (("v1", fixture([user(1, "ada")], version=1)), ("legacy", fixture([legacy])),
                        ("duplicate id", fixture([user(1, "ada"), user(1, "bob")])),
                        ("malformed", good[:-1]), ("oversized", good + " " * (4 * 1024 * 1024))):
        seed(unsafe, text)
        refuse(label)
    seed(unsafe, good)
    credentials = unsafe.store / "credentials.json"
    os.chmod(credentials, 0o644)
    refuse("wide file")
    os.chmod(credentials, 0o600)
    os.link(credentials, unsafe.root / "second")
    refuse("hard link")
    (unsafe.root / "second").unlink()
    os.chmod(unsafe.store, 0o755)
    refuse("wide root")
    os.chmod(unsafe.store, 0o700)
    credentials.rename(unsafe.root / "elsewhere")
    credentials.symlink_to(unsafe.root / "elsewhere")
    refuse("linked file")
    credentials.unlink()
    unsafe.store.rename(unsafe.root / "real-store")
    unsafe.store.symlink_to(unsafe.root / "real-store")
    refuse("linked root")


def configuration(binary, work):
    def admitted(name, text, env=None, mode=0o600):
        case = Case(binary, work, "config-" + name)
        if text is not None:
            put(case.home / ".config/noko/config.toml", text, mode)
        for key, value in (env or {}).items():
            case.env[key] = value
        case.invite("ada")
        return case

    def refused(case, label):
        before = snapshot(case.root)
        for args in (["invite", "ada"], ["users"]):
            case.expect(args, 2, err=CONFIG_ERROR, label=f"{label} {args}")
        check(snapshot(case.root) == before and not (case.home / ".noko").exists(), f"{label} had an effect")

    default = admitted("absent", None)
    check((default.store / "credentials.json").is_file(), "default root")
    check(not (default.home / ".config").exists(), "admission created the config directory")

    case = Case(binary, work, "config-selected")
    selected, ignored = case.root / "selected", case.root / "ignored"
    xdg = case.root / "xdg"
    put(xdg / "noko/config.toml", f'[paths]\nweb_auth_root = "{selected}"\n')
    put(case.home / ".config/noko/config.toml", f"[paths]\nweb_auth_root = '{ignored}-home'\n")
    case.env.update(XDG_CONFIG_HOME=str(xdg), NOKO_WEB_AUTH_ROOT=str(ignored))
    case.invite("ada")
    check((selected / "credentials.json").is_file(), "configured root")
    check(not ignored.exists() and not Path(f"{ignored}-home").exists() and not (case.home / ".noko").exists(), "decoys")

    admitted("empty-xdg", "# empty\n", env={"XDG_CONFIG_HOME": ""})
    admitted("missing-xdg", None, env={"XDG_CONFIG_HOME": str(work / "no-such-directory")})
    admitted("read-only", "[unknown]\nkey = 1\n", mode=0o400)
    admitted("limit", "#" * (1024 * 1024 - 1) + "\n")
    admitted("forms", "a = 1\nb = -2_000\nc = true\nd = 'x'\ne = \"\\u0041\"\n[f.g]\nh = [\n 'i', # j\n]\n"
             "[paths]\ndatabase = '/var/empty-noko/db'\nartifact_root = '/var/empty-noko/a'\n"
             "[tools]\ngit_executable = '/usr/bin/git'\n[plugin.catalog]\nkeys = ['k']\nurl = 'u'\n"
             "[sandbox.default_container]\nruntime = 'docker'\nprofile = 'p'\nimage = 'i'\n[plugin]\nz = 1\n")

    existing = work / "existing-file"
    put(existing, "x")
    texts = [
        "a = 1\na = 2\n", "[a]\n[a]\n", '"a" = 1\n', "a.b = 1\n", "a = {}\n", "[[a]]\n", "a = 1.5\n",
        "a = 1979-05-27\n", 'a = """x"""\n', b"\xef\xbb\xbfa = 1\n", b"a = '\xff'\n",
        "paths = 'x'\n", "[paths]\nother = '/a'\n", "[paths]\nweb_auth_root = 1\n",
        "[paths]\nweb_auth_root = 'relative'\n", "[paths]\nweb_auth_root = '/'\n",
        "[paths]\nevent_root = '/a/../b'\n", "[paths]\ndatabase = '/db'\n", "[paths.more]\n",
        f"[paths]\ndatabase = '{work}'\n", f"[paths]\nartifact_root = '{existing}'\n",
        f"[paths]\nevent_root = '{existing}'\n", "[tools]\nother = '/a'\n", "[plugin.catalog]\nother = 'x'\n",
        "[sandbox.default_container]\nruntime = 'other'\n", "[sandbox.default_container]\nimage = 'a b'\n",
        "#" * (1024 * 1024) + "\n",
    ]
    for index, text in enumerate(texts):
        case = Case(binary, work, f"config-refused-{index}")
        put(case.home / ".config/noko/config.toml", text)
        refused(case, f"config text {index}")

    for label, mode in (("wide", 0o644), ("executable", 0o700)):
        case = Case(binary, work, "config-" + label)
        put(case.home / ".config/noko/config.toml", "a = 1\n", mode)
        refused(case, label)

    for label in ("live-link", "dangling-link", "linked-parent", "fifo", "hard-link", "file-parent"):
        case = Case(binary, work, "config-" + label)
        directory = case.home / ".config" / "noko"
        leaf = directory / "config.toml"
        target = case.root / "target" / "noko" / "config.toml"
        put(target, "a = 1\n")
        if label == "linked-parent":
            (case.home / ".config").symlink_to(case.root / "target")
        elif label == "file-parent":
            put(case.home / ".config", "x")
        else:
            directory.mkdir(parents=True)
            if label == "live-link":
                leaf.symlink_to(target)
            elif label == "dangling-link":
                leaf.symlink_to(case.root / "nowhere")
            elif label == "fifo":
                os.mkfifo(leaf, 0o600)
            else:
                os.link(target, leaf)
        refused(case, label)

    for index, env in enumerate(({"HOME": ""}, {"HOME": "relative"}, {"XDG_CONFIG_HOME": "relative"},
                                 {"HOME": "/a/../b"}, {"XDG_CONFIG_HOME": "/a\nb"})):
        case = Case(binary, work, f"config-env-{index}")
        case.env.update(env)
        refused(case, f"environment {env}")
    case = Case(binary, work, "config-no-home")
    del case.env["HOME"]
    case.env["XDG_CONFIG_HOME"] = str(case.root / "xdg")
    case.expect(["users"], 2, err=CONFIG_ERROR)


def closed_stdout(case, *args):
    read_end, write_end = os.pipe()
    os.close(read_end)
    try:
        done = subprocess.run(case.command(*args), env=case.env, cwd=case.root, stdin=subprocess.DEVNULL,
                              stdout=write_end, stderr=subprocess.PIPE, timeout=60)
    finally:
        os.close(write_end)
    return done.returncode, done.stderr


def failures_and_concurrency(binary, work):
    case = Case(binary, work, "output")
    code, err = closed_stdout(case, "invite", "ada")
    check(code == 1, f"closed stdout: exit {code}")
    check(err == b"noko auth: the invitation was stored but writing it failed\n", "closed stdout message")
    check([row["name"] for row in case.rows()] == ["ada"], "the committed invitation is listed")
    before = snapshot(case.home)
    for args in (["users"], ["users", "--output", "text"], ["--help"]):
        got = closed_stdout(case, *args)
        check(got == (1, b"noko auth: writing the result failed\n"), f"closed stdout {args}: {got}")
    check(snapshot(case.home) == before, "a failed listing wrote")

    many = Case(binary, work, "parallel")
    names = [f"writer-{index}" for index in range(8)]
    running = [subprocess.Popen(many.command("invite", name), env=many.env, cwd=many.root, stdin=subprocess.DEVNULL,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) for name in names]
    codes = [process.wait(timeout=120) for process in running]
    check(codes == [0] * len(names), f"parallel invites: {codes}")
    check([row["name"] for row in many.rows()] == names, "a parallel writer was lost")
    check(len(many.state()["invitations"]) == len(names), "a parallel invitation was lost")


# The device store's own schema, word for word: any other definition is refused.
DEVICE_SCHEMA = (
    "CREATE TABLE device_meta (id INTEGER PRIMARY KEY CHECK (id = 1), origin TEXT NOT NULL, last_now_sec INTEGER NOT NULL)",
    "CREATE TABLE devices (device_id TEXT PRIMARY KEY, secret_sha256 BLOB NOT NULL, code TEXT NOT NULL, created_at_sec INTEGER NOT NULL, expires_at_sec INTEGER NOT NULL, status INTEGER NOT NULL, user_name TEXT, revoked INTEGER NOT NULL DEFAULT 0)",
    "CREATE TABLE device_starts (id INTEGER PRIMARY KEY AUTOINCREMENT, started_at_sec INTEGER NOT NULL)",
    "CREATE INDEX devices_by_status ON devices(status, expires_at_sec)",
    "CREATE INDEX devices_used ON devices(created_at_sec DESC, device_id) WHERE status = 2 AND revoked = 0 AND user_name IS NOT NULL",
)
PENDING, AUTHORIZED, CONSUMED = 0, 1, 2
LISTED = 1024


def shared_device_codes(binary, work):
    case = Case(binary, work, "device-codes")
    case.invite("kim")
    root = mkdir(case.root / "device-auth")
    case.env["NOKO_DEVICE_AUTH_ROOT"] = str(root)
    database = root / "device_auth.sqlite"
    put(database, b"")
    now = int(time.time())

    def row(name, code, age, status=PENDING, life=3600, user=None):
        return (digest(name), hashlib.sha256(name.encode()).digest(), code, now - age, now + life, status, user)

    # Long lived, so that nothing below depends on how fast this case runs. Every
    # "old" row is behind more newer used rows than one listing holds.
    rows = [
        row("old-twin", "TWINCODE", 3000),
        row("old-solo", "SOLOCODE", 3000),
        row("old-expired", "GONECODE", 3000, life=-10),
        row("old-stale-twin", "LIVECODE", 3000, life=-10),
    ]
    rows += [row(f"used-{n}", "USEDCODE", 2000 - n, status=CONSUMED, user="kim") for n in range(LISTED)]
    rows += [row("new-live", "LIVECODE", 200), row("new-twin", "TWINCODE", 100)]
    with sqlite3.connect(database) as db:
        for statement in DEVICE_SCHEMA:
            db.execute(statement)
        db.execute("INSERT INTO device_meta(id, origin, last_now_sec) VALUES(1, ?, 0)", (ORIGIN,))
        db.execute("PRAGMA application_id=1313097046")
        db.execute("PRAGMA user_version=1")
        db.executemany("INSERT INTO devices(device_id, secret_sha256, code, created_at_sec, expires_at_sec, status, user_name)"
                       " VALUES(?, ?, ?, ?, ?, ?, ?)", rows)
    db.close()

    def records():
        db = sqlite3.connect(database)
        try:
            return db.execute("SELECT * FROM devices ORDER BY device_id").fetchall()
        finally:
            db.close()

    def refused(message):
        return b"noko auth: " + message + b"\n"

    missing = refused(b"device not found, expired or already answered")
    several = refused(b"more than one device shows this code, use the device ID")

    before = records()
    case.expect(["approve-device", "--", "twincode", "kim"], 1, err=several)
    case.expect(["revoke-device", "--", "TWINCODE"], 1, err=several)
    case.expect(["approve-device", "--", "GONECODE", "kim"], 1, err=missing)
    case.expect(["revoke-device", "--", "gonecode"], 1, err=missing)
    case.expect(["revoke-device", "--", "USEDCODE"], 1, err=missing, label="a used device needs its ID")
    check(records() == before, "a refusal changed a device")

    # One match, also behind the listing limit, and beside an expired twin.
    solo, live = digest("old-solo"), digest("new-live")
    case.expect(["approve-device", "--", "SoloCode", "kim"], 0, f"Approved device {solo} for kim\n".encode())
    case.expect(["revoke-device", "--", "solocode"], 0, f"Revoked device {solo}\n".encode())
    case.expect(["revoke-device", "--", "livecode"], 0, f"Refused device {live}\n".encode())

    # IDs are unaffected by a shared code, including a used one.
    twin, used = digest("old-twin"), digest("used-0")
    case.expect(["approve-device", "--", twin, "kim"], 0, f"Approved device {twin} for kim\n".encode())
    case.expect(["revoke-device", "--", "twincode"], 1, err=several)
    case.expect(["revoke-device", "--", used], 0, f"Revoked device {used}\n".encode())

    code, out, err = case.run("devices", "--output", "json")
    check(code == 0 and err == b"", f"devices: exit {code} stderr {err[:400]!r}")
    listed = json.loads(out)
    check(listed["truncated"] is True and len(listed["devices"]) == LISTED, "the listing is not cut")
    check(listed["devices"][0]["id"] == digest("new-twin"), "the listing is not newest first")
    check(all(device["id"] != twin for device in listed["devices"]), "the older match is listed")
    code, out, err = case.run("devices")
    check(code == 0 and err == refused(b"more devices exist than are shown"), f"devices text: exit {code} stderr {err[:400]!r}")

    # A damaged matching row is a store failure, not a missing device.
    with sqlite3.connect(database) as db:
        db.execute("INSERT INTO devices(device_id, secret_sha256, code, created_at_sec, expires_at_sec, status)"
                   " VALUES('short', ?, 'HURTCODE', ?, ?, 0)", (bytes(32), now - 3000, now + 3600))
    db.close()
    before = records()
    unavailable = refused(b"device store unavailable")
    case.expect(["approve-device", "--", "HURTCODE", "kim"], 1, err=unavailable)
    case.expect(["revoke-device", "--", "HURTCODE"], 1, err=unavailable)
    check(records() == before, "a failed store changed a device")


CASES = (help_and_grammar, origins, listing_and_revocation, stored_records, configuration, failures_and_concurrency,
         shared_device_codes)


def main(argv):
    if len(argv) == 3 and argv[0] == "--smoke":
        try:
            case = Case(argv[2], Path(argv[1]), "smoke")
            case.invite("smoke")
            check([row["name"] for row in case.rows()] == ["smoke"], "smoke listing")
        except AssertionError as error:
            print(f"smoke failed: {error}")
            return 1
        print("smoke passed")
        return 0
    if len(argv) < 2:
        print("usage: cli.py WORKDIR BINARY...", file=sys.stderr)
        return 2
    base = Path(argv[0])
    for index, binary in enumerate(argv[1:]):
        work = mkdir(base / f"binary-{index}")
        for case in CASES:
            case(binary, work)
            print(f"ok   {case.__name__} {binary}", flush=True)
    print(f"auth CLI acceptance passed for {len(argv) - 1} binaries")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
