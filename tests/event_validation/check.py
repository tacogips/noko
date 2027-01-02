#!/usr/bin/env python3
"""Real CLI fixtures for `noko events validate`.

Usage: check.py DEBUG_NOKO SPEED_NOKO (absolute paths).

Every case uses synthetic files in a fresh private run directory. Catalogs are
seeded through the real catalog CLI. Nothing reads a user folder or the network.
Provider names on PATH are shims that record a launch. File trees are compared
before and after each validation. Attempted opens and network calls are not
traced at the system call level.
"""
import atexit
import fcntl
import hashlib
import json
import os
import secrets
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

if len(sys.argv) != 3 or not all(os.path.isabs(a) for a in sys.argv[1:] if a) or not sys.argv[1] or sys.argv[1] == sys.argv[2]:
    sys.exit("usage: check.py ABS_DEBUG_NOKO ABS_SPEED_NOKO")
if not __debug__:
    sys.exit("assertions are required")
ROOT = Path(__file__).resolve().parents[2]
PREFIX = "noko: error: events validate: "
# Parent directories created by the fixtures must not be writable by others.
os.umask(0o077)


def private_run_dir():
    user_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                              stdin=subprocess.DEVNULL, timeout=30).stdout.decode().strip()
    env = dict(os.environ, ODIN_BUILD_ROOT=os.path.join(os.path.realpath(user_tmp), "odin"))
    root = subprocess.run(["python3", "-B", str(ROOT / "scripts" / "odin_paths.py")], check=True, env=env, cwd=ROOT,
                          stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=60).stdout.decode().strip()
    path = Path(tempfile.mkdtemp(prefix="run.", dir=root)).resolve()
    os.chmod(path, 0o700)
    atexit.register(shutil.rmtree, path, True)
    return path


PRIVATE = private_run_dir()
COUNTER = [0]


def mkdir(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(path, 0o700)
    return path


def put(path, data, mode=0o600):
    if os.path.lexists(path):
        os.unlink(path)
    path.write_bytes(data.encode() if isinstance(data, str) else data)
    os.chmod(path, mode)


def compact(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode()


def report(*diagnostics):
    return compact({"diagnostics": list(diagnostics)}) + b"\n"


def cron(ident="timer", schedule="0 * * * * *", **extra):
    return dict(kind="cron", id=ident, schedule=schedule, **extra)


def rule(ident, workflow, source="timer", template=None):
    return {"id": ident, "source": source, "workflow": workflow, "input_template": {} if template is None else template}


def literal(ident):
    return compact({"format": "noko-local-v1", "id": ident, "entryStepId": "s",
                    "nodes": [{"id": "n", "kind": "literal", "text": "hi"}], "steps": [{"id": "s", "nodeId": "n"}],
                    "transitions": []})


def tree(base):
    """Names, types, modes, sizes, modification times and content digests."""
    rows = []
    for directory, names, files in os.walk(base):
        for name in sorted(names + files):
            path = os.path.join(directory, name)
            st = os.lstat(path)
            digest = ""
            if os.path.isfile(path) and not os.path.islink(path) and st.st_mode & 0o400:
                with open(path, "rb") as handle:
                    digest = hashlib.sha256(handle.read()).hexdigest()
            rows.append((os.path.relpath(path, base), st.st_mode, st.st_size, st.st_mtime_ns, st.st_ino, digest))
    return sorted(rows)


class Fixture:
    def __init__(self, binary, label):
        COUNTER[0] += 1
        self.binary = binary
        self.job = mkdir(PRIVATE / f"{COUNTER[0]:03d}-{label}")
        self.home = mkdir(self.job / "home")
        self.events = mkdir(self.home / ".noko" / "nokoapp" / "events")
        self.project = mkdir(self.job / "project")
        self.config = mkdir(self.project / ".noko")
        self.store = mkdir(self.job / "store")
        self.tmp = mkdir(self.job / "tmp")
        shims = mkdir(self.job / "shims")
        self.launches = self.job / "launches"
        put(self.launches, "")
        for name in ("codex", "claude", "gemini", "antigravity", "cursor-agent", "sh", "git"):
            put(shims / name, f"#!/bin/sh\necho {name} >> '{self.launches}'\nexit 97\n", 0o700)
        self.env = {"PATH": f"{shims}:/usr/bin:/bin", "HOME": str(self.home), "TMPDIR": str(self.tmp),
                    "TMP": str(self.tmp), "TEMP": str(self.tmp)}
        self.cwd = self.project
        # Descriptors the noko child inherits.
        self.pass_fds = ()

    def catalog_env(self, config=None):
        return {"NOKO_CATALOG_CONFIG": str(config or self.config), "NOKO_CATALOG_STORE": str(self.store),
                "NOKO_CATALOG_PROJECT": str(self.project)}

    def with_catalog(self, config=None):
        self.env.update(self.catalog_env(config))

    def write_events(self, sources=None, rules=(), **extra):
        put(self.events / "events.json", compact(dict(sources=[cron()] if sources is None else sources,
                                                      rules=list(rules), **extra)))

    def run(self, *args, env=None):
        done = subprocess.run([self.binary, "events", *args], cwd=self.cwd, env=env or self.env, capture_output=True,
                              stdin=subprocess.DEVNULL, timeout=60, pass_fds=self.pass_fds)
        return done.returncode, done.stdout, done.stderr

    def validate(self, *args, env=None):
        """Every validation leaves the whole fixture unchanged and starts nothing."""
        before = tree(self.job)
        result = self.run("validate", *args, env=env)
        assert tree(self.job) == before, ("validation changed a file", args)
        assert self.launches.read_bytes() == b"", ("validation started a program", args)
        return result

    def clean(self, *args, env=None):
        result = self.validate(*args, env=env)
        assert result == (0, report(), b""), (args, result)

    def diagnosed(self, *diagnostics, args=()):
        result = self.validate(*args)
        assert result == (1, report(*diagnostics), b""), (diagnostics, result)

    def failed(self, reason, args=(), env=None):
        result = self.validate(*args, env=env)
        assert result == (1, b"", f"{PREFIX}{reason}\n".encode()), (reason, args, result)

    def catalog(self, *args, ok=True):
        done = subprocess.run([self.binary, "workflow", "catalog", *args], cwd=self.cwd,
                              env=dict(self.env, **self.catalog_env(self.authority)), capture_output=True,
                              stdin=subprocess.DEVNULL, timeout=60)
        assert (done.returncode == 0) == ok, (args[:2], done.returncode, done.stderr[:300])
        return done.stdout

    def seed(self, config=None):
        self.authority = config or self.config
        self.catalog("init")

    def change(self, verb, *args, ok=True, flags=()):
        out = self.catalog(verb, *args, *flags, "--request", secrets.token_hex(16), "--reason", "fixture", ok=ok)
        return json.loads(out)["snapshots"][0] if ok else None

    def add(self, ident, source=None, ok=True, flags=()):
        put(self.project / f"{ident}.json", literal(ident) if source is None else source)
        return self.change("import", ident, f"{ident}.json", ok=ok, flags=flags)


def usage_and_help(binary):
    fx = Fixture(binary, "usage")
    put(fx.events / "events.json", "not read")
    os.chmod(fx.events / "events.json", 0o000)
    for args in (("--help", "validate"), ("validate", "--help"), ("validate", "-h"), ("--output", "json", "validate", "--help")):
        code, out, err = fx.run(*args, env={"PATH": "/usr/bin:/bin"})
        assert code == 0 and out.startswith(b"Usage: noko events validate") and err == b"", (args, code, out, err)
    for args, reason in (
            (("validate", "extra"), "unexpected operand"),
            (("validate", "--event-root", "/tmp"), "unknown option"),
            (("--event-root", "/tmp", "validate"), "unknown option"),
            (("validate", "--scope", "workspace"), "invalid scope"),
            (("validate", "--output", "yaml"), "invalid output format"),
            (("validate", "--output"), "missing option value"),
            (("validate", "--scope="), "missing option value"),
            (("validate", "--scope", "user", "--scope", "user"), "duplicate option"),
            (("validate", "--limit", "1001"), "limit must be between 1 and 1000"),
            (("validate", "--status", "done"), "invalid event status")):
        result = fx.run(*args, env={"PATH": "/usr/bin:/bin"})
        assert result == (2, b"", f"{PREFIX}{reason}\n".encode()), (args, result)
    # Another verb keeps its own parser when an argument says validate.
    code, out, err = fx.run("receive", "validate")
    assert code == 2 and PREFIX.encode() not in err, (code, err)
    code, out, err = fx.run("occurrence", "validate")
    assert code != 0 and PREFIX.encode() not in err, (code, err)


def reproductions_and_modes(binary):
    fx = Fixture(binary, "modes")
    fx.write_events()
    trap = fx.job / "trap"
    os.mkfifo(trap, 0o600)
    for output in ("json", "jsonl", "text", "table"):
        fx.clean("--output", output)
    for args in (("--scope", "user"), ("--scope=project", "--dry-run", "--read-only"), ("--limit", "1", "--status", "failed"),
                 ("--event-file", str(trap), "--file", str(trap), "--mock-scenario", str(trap),
                  "--runtime-environment-channel", "stdin")):
        fx.clean(*args)
    assert fx.run("--output", "json", "validate") == (0, report(), b"")
    fx.write_events(sources=[{"kind": "chat-sdk", "id": "chat"}])
    for output in ("json", "text"):
        fx.diagnosed("unsupported source kind", args=("--output", output))
    # A broken output pipe never reports success.
    fx.write_events()
    reader, writer = os.pipe()
    os.close(reader)
    done = subprocess.run([binary, "events", "validate"], env=fx.env, cwd=fx.cwd, stdout=writer, stderr=subprocess.PIPE,
                          stdin=subprocess.DEVNULL, timeout=60)
    os.close(writer)
    assert (done.returncode, done.stderr) == (1, f"{PREFIX}writing the result failed\n".encode()), done


def configuration(binary):
    fx = Fixture(binary, "config")
    fx.write_events()
    xdg = mkdir(fx.job / "xdg")
    mkdir(xdg / "noko")
    mkdir(fx.home / ".config" / "noko")
    other = mkdir(fx.job / "other-events")
    put(other / "events.json", compact({"sources": [{"kind": "custom", "id": "x"}], "rules": []}))
    home_config = fx.home / ".config" / "noko" / "config.toml"
    xdg_config = xdg / "noko" / "config.toml"
    put(home_config, f"[paths]\nevent_root = \"{other}\"\n")
    fx.diagnosed("unsupported source kind")
    # XDG takes precedence. Without its file the default root applies.
    fx.env["XDG_CONFIG_HOME"] = str(xdg)
    fx.clean()
    put(xdg_config, f"[paths]\nevent_root = '{other}'\n")
    fx.diagnosed("unsupported source kind")
    for text in ("[paths]\nunknown = '/x'\n", "[paths]\nevent_root = 'relative'\n", "[paths\n",
                 "[paths]\nevent_root = '/a'\nevent_root = '/b'\n", "[paths]\nevent_root = 1\n"):
        put(xdg_config, text)
        fx.failed("configuration refused")
    put(xdg_config, "", 0o644)
    fx.failed("configuration refused")
    os.unlink(xdg_config)
    os.symlink(home_config, xdg_config)
    fx.failed("configuration refused")
    os.unlink(xdg_config)
    put(xdg_config, "#" * (1 << 20) + "\n")
    fx.failed("configuration refused")
    put(xdg_config, "")
    fx.clean()
    fx.env["XDG_CONFIG_HOME"] = "relative"
    fx.failed("configuration refused")
    del fx.env["XDG_CONFIG_HOME"]
    del fx.env["HOME"]
    fx.failed("configuration refused")


def event_file(binary):
    fx = Fixture(binary, "file")
    path = fx.events / "events.json"
    unreadable, invalid = "cannot read event configuration", "invalid event configuration"
    fx.diagnosed(unreadable)
    put(path, "{")
    fx.diagnosed(invalid)
    for text in ('{"sources":[],"rules":[],"a":1,"\\u0061":2}', '{"sources":{},"rules":[]}',
                 '{"sources":[],"rules":[{"id":"r","source":"s","workflow":"w"}]}',
                 '{"sources":[{"kind":"webhooky","id":"w"}],"rules":[]}'):
        put(path, text)
        fx.diagnosed(invalid)
    body = '{"sources":[],"rules":[]}'
    put(path, body + " " * ((1 << 20) - len(body)))
    fx.clean()
    put(path, body + " " * ((1 << 20) - len(body) + 1))
    fx.diagnosed(invalid)
    put(path, body, 0o644)
    fx.diagnosed(unreadable)
    put(path, body)
    os.link(path, fx.events / "second")
    fx.diagnosed(unreadable)
    os.unlink(fx.events / "second")
    os.unlink(path)
    os.mkfifo(path, 0o600)
    fx.diagnosed(unreadable)
    os.unlink(path)
    put(fx.job / "target.json", body)
    os.symlink(fx.job / "target.json", path)
    fx.diagnosed(unreadable)
    os.unlink(path)
    put(path, body)
    os.chmod(fx.events, 0o755)
    fx.diagnosed(unreadable)
    os.chmod(fx.events, 0o700)
    fx.clean()


def diagnostics(binary):
    fx = Fixture(binary, "diagnostics")
    # No catalog variables exist, so any lookup would change these results.
    fx.write_events(sources=[cron(), cron()], rules=[rule("r", "w"), rule("r", "w")])
    fx.diagnosed("duplicate source id: timer", "duplicate rule id: r")
    fx.write_events(sources=[cron("a/b"), cron("a%2Fb")])
    fx.clean()
    fx.write_events(sources=[cron("p", "nope", paused=True), {"kind": "webhook", "id": "h", "overlapPolicy": "skip"},
                             {"kind": "webhook", "id": "i", "overlap_policy": "queue"}, {"kind": "custom", "id": "c"}],
                    rules=[rule("r", "w", "gone", {"a": ["{{ nope }}", "{{open"]})], env_names=["lower"])
    fx.diagnosed("invalid cron schedule", "overlapPolicy is only valid for cron sources",
                 "overlapPolicy is only valid for cron sources", "unsupported source kind", "unknown source: gone",
                 "unresolved template reference: nope", "unclosed template reference", "invalid environment name: lower")
    fx.write_events(sources=[{"kind": k, "id": k} for k in ("discord-gateway", "slack-gateway", "telegram-gateway")])
    fx.clean()
    base = {"kind": "webhooky", "id": "w", "fetch_uuid": "abc-123"}
    for change in ({"fetch_uuid": "no_underscore"}, {"plugin": "Bad"}, {"hook": "-x"}, {"env": ["A", "A"]},
                   {"env": [f"A{n}" for n in range(33)]}):
        fx.write_events(sources=[dict(base, **change)])
        fx.diagnosed("invalid webhooky source configuration")
    fx.write_events(sources=[base], rules=[])
    fx.clean()
    marker = secrets.token_hex(8)
    fx.write_events(rules=[rule(marker, "w", "s\"\\\n" + marker)])
    fx.diagnosed("unknown source: s\"\\\n" + marker)


def catalog_cases(binary):
    fx = Fixture(binary, "catalog")
    live, other, gone = ("w" + secrets.token_hex(6) for _ in range(3))
    allowed = {"a": "{{event.id}} {{ source.x }} {{binding.y}} {{event.payload.z}}"}
    fx.write_events(rules=[rule("first", live, template=allowed)])
    # A rule needs a catalog. Missing bindings are an infrastructure failure.
    fx.failed("catalog failed")
    fx.with_catalog()
    fx.failed("catalog failed")
    fx.seed()
    head = fx.add(live)
    fx.clean()
    fx.clean("--scope", "project")
    fx.clean("--scope", "all")
    fx.failed("scope not admitted", args=("--scope", "user"))
    fx.cwd = fx.job
    fx.failed("scope not admitted", args=("--scope", "project"))
    fx.clean()
    fx.cwd = fx.project
    mismatched = dict(fx.env, NOKO_CATALOG_PROJECT=str(fx.job))
    fx.failed("scope not admitted", args=("--scope", "project"), env=mismatched)
    descriptor_pair(fx)

    put(fx.project / "cycle.json", compact({
        "format": "noko-local-v1", "id": "cycle", "entryStepId": "s", "nodes": [{"id": "n", "kind": "literal", "text": "x"}],
        "steps": [{"id": "s", "nodeId": "n"}], "transitions": [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "s"}}]}))
    fx.change("import", "cycle", "cycle.json", ok=False)
    fx.add("twice", compact({
        "format": "noko-local-v1", "id": "twice", "entryStepId": "s",
        "nodes": [{"id": "n", "kind": "literal", "text": "x"}, {"id": "n", "kind": "literal", "text": "y"}],
        "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}), ok=False)
    fx.add("typed", compact({
        "format": "noko-plan-1", "id": "typed", "entryStepId": "s0", "parameters": [{"name": "p", "type": "text"}],
        "nodes": [{"id": "n0", "kind": "literal", "text": {"param": "p"}}], "steps": [{"id": "s0", "nodeId": "n0"}],
        "transitions": []}), flags=("--param", "p=x"))
    fx.write_events(rules=[rule("one", live), rule("two", other), rule("three", live), rule("four", "cycle"),
                           rule("five", "twice"), rule("six", "a/b"), rule("seven", "typed")])
    fx.diagnosed("rule two: unknown workflow", "rule four: unknown workflow", "rule five: unknown workflow",
                 "rule six: unknown workflow", "rule seven: workflow admission failed")

    # Paused sources are still resolved. Delete, restore and update between reads.
    fx.write_events(sources=[cron(paused=True)], rules=[rule("first", live), rule("second", gone)])
    fx.add(gone)
    fx.clean()
    deleted = fx.change("delete", live, flags=("--expected", head))
    fx.diagnosed("rule first: workflow is deactivated")
    restored = fx.change("restore", live, head, flags=("--expected", deleted))
    fx.clean()
    # Each update is seen by the next validation. The first needs a binding that validation never supplies.
    put(fx.project / "bound.json", compact({
        "format": "noko-plan-1", "id": live, "entryStepId": "s0", "parameters": [{"name": "p", "type": "text"}],
        "nodes": [{"id": "n0", "kind": "literal", "text": {"param": "p"}}], "steps": [{"id": "s0", "nodeId": "n0"}],
        "transitions": []}))
    bound = fx.change("update", live, "bound.json", flags=("--expected", restored, "--param", "p=x"))
    fx.diagnosed("rule first: workflow admission failed")
    put(fx.project / "unbound.json", literal(live))
    fx.change("update", live, "unbound.json", flags=("--expected", bound))
    fx.clean()

    # Damage, wrong authority, recovery and a held writer each fail the whole batch.
    fx.write_events(rules=[rule("first", "absent"), rule("second", gone)])
    database = fx.store / "catalog.sqlite"
    with sqlite3.connect(database) as db:
        original = db.execute("SELECT bytes FROM content WHERE id=?", (gone,)).fetchone()[0]
        db.execute("UPDATE content SET bytes=? WHERE id=?", (b"x" * len(original), gone))
    db.close()
    fx.failed("catalog failed")
    with sqlite3.connect(database) as db:
        db.execute("UPDATE content SET bytes=? WHERE id=?", (original, gone))
    db.close()
    fx.diagnosed("rule first: unknown workflow")
    authority = fx.config / "catalog.authority"
    saved = authority.read_bytes()
    authority.write_bytes(saved[:-1] + bytes([saved[-1] ^ 1]))
    fx.failed("catalog failed")
    authority.write_bytes(saved)
    put(fx.store / "catalog.sqlite-journal", "x")
    fx.failed("catalog failed")
    os.unlink(fx.store / "catalog.sqlite-journal")
    with open(fx.store / "catalog.lock", "rb") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        fx.failed("catalog failed")
    # A missing database is a failure and is never created again.
    aside = fx.store / "catalog.sqlite.aside"
    os.rename(database, aside)
    fx.failed("catalog failed")
    os.rename(aside, database)
    fx.diagnosed("rule first: unknown workflow")

    # Independent readers agree on the typed file and the stored rows.
    document = json.loads((fx.events / "events.json").read_bytes())
    assert [r["workflow"] for r in document["rules"]] == ["absent", gone]
    with sqlite3.connect(f"file:{database}?mode=ro", uri=True) as db:
        assert db.execute("SELECT live FROM heads WHERE id=?", (gone,)).fetchone() == (1,)
        assert db.execute("SELECT count(*) FROM heads WHERE id='absent'").fetchone() == (0,)
    db.close()


def descriptor_pair(fx):
    """The inherited descriptor form of the catalog bindings, and a refused mixed pair."""
    paths = {"NOKO_CATALOG_CONFIG": fx.config, "NOKO_CATALOG_STORE": fx.store, "NOKO_CATALOG_PROJECT": fx.project}
    opened = {key: os.open(path, os.O_RDONLY | os.O_DIRECTORY) for key, path in paths.items()}
    plain = {key: value for key, value in fx.env.items() if key not in paths}
    env = dict(plain, **{f"{key}_FD": str(fd) for key, fd in opened.items()})
    mixed = dict(fx.env, NOKO_CATALOG_STORE_FD=str(opened["NOKO_CATALOG_STORE"]))
    del mixed["NOKO_CATALOG_STORE"]
    fx.pass_fds = tuple(opened.values())
    try:
        fx.clean(env=env)
        fx.clean("--scope", "project", env=env)
        fx.failed("scope not admitted", args=("--scope", "user"), env=env)
        fx.failed("catalog failed", env=mixed)
    finally:
        fx.pass_fds = ()
        for fd in opened.values():
            os.close(fd)


def user_scope(binary):
    fx = Fixture(binary, "user")
    xdg = mkdir(fx.job / "xdg")
    personal = mkdir(xdg / "noko")
    fx.env["XDG_CONFIG_HOME"] = str(xdg)
    name = "w" + secrets.token_hex(6)
    fx.write_events(rules=[rule("first", name)])
    fx.with_catalog(personal)
    fx.seed(personal)
    fx.add(name)
    fx.clean("--scope", "user")
    fx.clean("--scope", "auto")
    fx.failed("scope not admitted", args=("--scope", "project"))


for noko in check_modes.given(sys.argv[1:]):
    for case in (usage_and_help, reproductions_and_modes, configuration, event_file, diagnostics, catalog_cases, user_scope):
        case(noko)
        print(f"ok {case.__name__} {os.path.basename(os.path.dirname(noko))}", flush=True)
print("event validation CLI fixtures passed")
