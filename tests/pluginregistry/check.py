"""Drive the built noko executable through the local plugin lifecycle.

usage: check.py [--only NAME] SCRATCH_DIR NOKO [NOKO...]

Every binary runs offline against synthetic private stores below SCRATCH_DIR.
Fixtures are written here, never by the production codec, and written
documents are checked with this independent decoder.
"""
import fcntl
import hashlib
import json
import os
import pathlib
import stat
import subprocess
import sys
import time

CANARY = "canary-7f3a"
ORDER = ["enabled", "binary_digests", "trust_tier", "trust_tier_migrated", "id", "installed_at",
         "manifest_digest", "root_path", "source_kind", "source_uri", "updated_at"]
MANIFEST = "id='{}'\nname='Fixture'\nversion='1.0.0'\n"
THEN = "2025-01-02T03:04:05Z"
failures = []
checked = 0


def check(cond, what, detail=""):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what} {detail}")


def snapshot(root):
    """Content, mode, identity and write time of every entry, without following links."""
    out = {}
    for base, dirs, files in os.walk(root):
        for name in dirs + files:
            path = os.path.join(base, name)
            info = os.lstat(path)
            data = None
            if stat.S_ISREG(info.st_mode):
                data = hashlib.sha256(pathlib.Path(path).read_bytes()).hexdigest()
            elif stat.S_ISLNK(info.st_mode):
                data = os.readlink(path)
            out[path] = (info.st_mode, info.st_ino, info.st_mtime_ns, data)
    return out


def private_dir(path):
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def private_file(path, data):
    path.write_bytes(data if isinstance(data, bytes) else data.encode())
    os.chmod(path, 0o600)
    return path


def strict(pairs):
    keys = [k for k, _ in pairs]
    if len(keys) != len(set(keys)):
        raise ValueError("duplicate key")
    return dict(pairs)


class World:
    """One synthetic HOME and work directory with their stores."""

    def __init__(self, scratch, binary, label):
        self.bin = binary
        self.base = private_dir(scratch / label)
        self.home = private_dir(self.base / "home dir")
        self.work = private_dir(self.base / "work")

    def store(self, scope="user"):
        return (self.home if scope == "user" else self.work) / ".noko" / "plugins"

    def make_store(self, scope="user"):
        root = self.store(scope)
        private_dir(root.parent)
        private_dir(root)
        for name in ("installed", "config", "state", "logs"):
            private_dir(root / name)
        private_file(root / ".registry.lock", b"")
        return root

    def source(self, name, ident, manifest=None):
        path = private_dir(self.base / name)
        (path / "noko-plugin.toml").write_text(manifest or MANIFEST.format(ident))
        os.chmod(path / "noko-plugin.toml", 0o644)
        return path

    def record(self, ident, root, scope="user", installed=False, tier="Read", **over):
        if installed:
            root = self.store(scope) / "installed" / ident
            if not root.exists():
                private_dir(root)
                private_file(root / "noko-plugin.toml", MANIFEST.format(ident))
        manifest = root / "noko-plugin.toml"
        row = {
            "enabled": True,
            "binary_digests": {},
            "trust_tier": tier,
            "id": ident,
            "installed_at": THEN,
            "manifest_digest": hashlib.sha256(manifest.read_bytes()).hexdigest(),
            "root_path": str(root),
            "source_kind": "Installed" if installed else "Linked",
            "source_uri": "https://example.invalid/fixture" if installed else root.as_uri(),
            "updated_at": THEN,
        }
        row.update(over)
        return row

    def write(self, records, scope="user"):
        text = json.dumps({"records": records, "version": 1}, separators=(",", ":")) + "\n"
        return private_file(self.store(scope) / "registry.json", text)

    def read(self, scope="user"):
        raw = (self.store(scope) / "registry.json").read_bytes()
        doc = json.loads(raw, object_pairs_hook=strict)
        check(raw.endswith(b"}\n") and raw.count(b"\n") == 1, "written document is one compact line")
        check(list(doc) == ["records", "version"] and doc["version"] == 1, "document shape")
        ids = [r["id"] for r in doc["records"]]
        check(ids == sorted(ids), "records ascend by id", str(ids))
        for row in doc["records"]:
            check(list(row) == [k for k in ORDER if k in row], "writer member order", str(list(row)))
        return {r["id"]: r for r in doc["records"]}

    def run(self, *args, cwd=None):
        env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home)}
        return subprocess.run([str(self.bin), "plugin", *args], cwd=str(cwd or self.work), env=env,
                              capture_output=True, timeout=60)

    def popen(self, *args):
        env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home)}
        return subprocess.Popen([str(self.bin), "plugin", *args], cwd=str(self.work), env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def ok(self, out, *args, cwd=None):
        r = self.run(*args, cwd=cwd)
        check(r.returncode == 0 and r.stdout == out.encode() and r.stderr == b"", f"{args} succeeds quietly",
              f"rc={r.returncode} out={r.stdout[:200]!r} err={r.stderr[:200]!r}")
        return r

    def refused(self, *args, code=1, say=None):
        before = snapshot(self.base)
        r = self.run(*args)
        check(r.returncode == code and r.stdout == b"", f"{args} is refused with {code}",
              f"rc={r.returncode} out={r.stdout[:200]!r} err={r.stderr[:200]!r}")
        check(0 < len(r.stderr) < 400, f"{args} gives a bounded diagnostic")
        check(CANARY.encode() not in r.stderr and str(self.base).encode() not in r.stderr,
              f"{args} echoes no input or path", repr(r.stderr))
        if say:
            check(say.encode() in r.stderr, f"{args} reports {say!r}", repr(r.stderr))
        check(snapshot(self.base) == before, f"{args} has no side effect")
        return r


def row(ident, state, source="linked"):
    return f'{{"name":"{ident}","source":"{source}","state":"{state}","version":"1.0.0"}}'


def lifecycle(scratch, binary, label):
    w = World(scratch, binary, label + "-life")
    w.ok("", "list")
    w.ok("[]\n", "list", "--output", "json")
    for op in ("enable", "disable", "log"):
        w.refused(op, "fixture", say="not registered")
    check(not (w.home / ".noko").exists(), "missing targets create nothing")

    w.make_store()
    w.ok("", "list")
    w.ok("[]\n", "list", "--output", "json")
    source = w.source("src", "fixture")
    zeta = w.record("zeta", None, installed=True, tier="Admin", trust_tier_migrated=True)
    del zeta["binary_digests"]
    zeta = {k: zeta[k] for k in ORDER if k in zeta}
    w.write([zeta, w.record("fixture", source)])
    before = {"zeta": zeta, "fixture": w.record("fixture", source)}
    both = "[" + row("fixture", "enabled") + "," + row("zeta", "enabled", "installed") + "]\n"
    kept = snapshot(w.base)
    w.ok(both, "list", "--output", "json")
    w.ok("fixture\tenabled\nzeta\tenabled\n", "list", "--scope", "user", "--scope", "user")
    check(snapshot(w.base) == kept, "listing changes nothing")
    w.refused("disable", "fixture", "--scope", "project", say="not registered")
    w.refused("list", "--working-dir", str(w.work), "--working-dir", str(w.home), code=2, say="usage")
    w.ok("", "disable", "fixture")
    after = w.read()
    check(after["zeta"] == before["zeta"], "peer record is preserved")
    changed = {k for k in after["fixture"] if after["fixture"][k] != before["fixture"][k]}
    check(changed == {"enabled", "updated_at"}, "only two members change", str(changed))
    w.ok("fixture\tdisabled\nzeta\tenabled\n", "list", "--output", "text")
    w.ok("[" + row("fixture", "disabled") + "," + row("zeta", "enabled", "installed") + "]\n",
         "list", "--output", "json")
    kept = snapshot(w.base)
    w.ok("", "disable", "fixture")
    check(snapshot(w.base) == kept, "repeated disable keeps bytes, identity and time")
    w.ok("", "enable", "fixture")
    w.ok("fixture\tenabled\nzeta\tenabled\n", "list")
    kept = snapshot(w.base)
    w.ok("", "enable", "fixture")
    check(snapshot(w.base) == kept, "repeated enable keeps bytes, identity and time")
    w.refused("enable", "absent", say="not registered")

    # The same ID in an independent project store, selected only explicitly.
    w.make_store("project")
    w.write([w.record("fixture", source, scope="project")], "project")
    user = (w.store() / "registry.json").read_bytes()
    w.ok("", "disable", "fixture", "--scope", "project")
    check((w.store() / "registry.json").read_bytes() == user, "project change leaves the user store")
    w.ok("fixture\tdisabled\n", "list", "--scope", "project")
    w.ok("fixture\tdisabled\n", "list", "--working-dir", str(w.work), "--scope", "project", cwd=w.home)
    w.ok("", "list", "--scope", "project", cwd=w.home / ".noko")
    w.ok("fixture\tenabled\nzeta\tenabled\n", "list", "--scope", "user")
    w.refused("list", "--working-dir", str(w.base / CANARY), say="caller directory")

    # Suppression is neither consulted nor changed.
    suppressed = private_file(w.store() / "auto-install-suppressed.json", '["fixture"]\n')
    w.ok("", "disable", "fixture")
    w.ok("", "enable", "fixture")
    check(suppressed.read_text() == '["fixture"]\n', "suppression is untouched")

    for args in (["list", CANARY], ["list", "--state", "enabled"], ["list", "--output", "yaml"],
                 ["list", "--output=json"], ["list", "--limit", "1"], ["enable"], ["enable", "a", "b"],
                 ["disable", "--", "a"], ["log", "fixture", "--follow"], ["log", "--" + CANARY],
                 ["enable", "a", "--scope", CANARY], ["enable", "a", "--scope"],
                 ["enable", "a", "--working-dir", "--x"], ["enable", "a", "--scope=user"],
                 ["list", "--scope", "user", "--scope", "project"]):
        w.refused(*args, code=2, say="usage")
    for ident in ("Fixture", "../x", "a_b", "x" * 65, ""):
        w.refused("enable", ident, say="invalid plugin ID")
    w.refused("enable", "x" * 64, say="not registered")
    for word in ("config", "config-dir"):
        r = w.run(word, "fixture")
        check(b"noko plugin {list" not in r.stderr, f"sibling word {word} is not shadowed", repr(r.stderr))


def admission(scratch, binary, label):
    w = World(scratch, binary, label + "-admit")
    w.make_store()
    source = w.source("src", "fixture")
    other = w.source("other", "other")
    good = w.record("fixture", source)
    # Opaque values and unusual timestamp spellings must survive a peer write.
    hidden_null = w.record(f"{CANARY}-null", other, tier=None,
                           binary_digests={"/fx/unfamiliar entry": "b" * 64},
                           installed_at="2025-01-02T03:04:05.000+00:00",
                           updated_at="2025-01-02T12:04:05+09:00")
    hidden_gone = w.record(f"{CANARY}-gone", other)
    del hidden_gone["trust_tier"]
    w.write([good, hidden_null, hidden_gone])
    for args in (["list"], ["list", "--output", "json"]):
        r = w.run(*args)
        check(r.returncode == 0 and CANARY.encode() not in r.stdout + r.stderr, "hidden rows stay hidden")
        check(b"trust migration" in r.stderr, "hidden rows give a generic diagnostic", repr(r.stderr))
    for op in ("enable", "disable", "log"):
        w.refused(op, f"{CANARY}-null", say="not registered")
        w.refused(op, f"{CANARY}-gone", say="not registered")
    w.ok("", "disable", "fixture")
    kept = w.read()
    check(kept[f"{CANARY}-null"] == hidden_null and kept[f"{CANARY}-gone"] == hidden_gone,
          "hidden records are preserved")

    future = "2999-01-01T00:00:00Z"
    w.write([w.record("fixture", source, updated_at=future)])
    w.refused("disable", "fixture", say="clock")
    w.ok("", "enable", "fixture")

    def unusable(say, **over):
        w.write([w.record("fixture", source, enabled=False, **over)])
        w.refused("enable", "fixture", say=say)
        w.refused("list", "--output", "json", say=say)
        w.ok("fixture\tdisabled\n", "list")
        w.ok("", "disable", "fixture")

    unusable("registration changed", manifest_digest="0" * 64)
    unusable("unsupported checks", binary_digests={str(source / "run"): "a" * 64})
    for text, say in ((MANIFEST.format("another"), "registration changed"),
                      (MANIFEST.format("fixture") + "[[commands]]\nname='x'\n", "unsupported checks"),
                      (MANIFEST.format("fixture") + "id='fixture'\n", "unsupported checks"),
                      ("id='fixture'\nname='F'\nversion='1'\n", "unsupported checks")):
        (source / "noko-plugin.toml").write_text(text)
        unusable(say)
    # The manifest size bound, at the limit and one byte beyond it.
    limit = 16 * 1024 * 1024
    head = MANIFEST.format("fixture")
    full = head + "#" + "x" * (limit - len(head) - 2) + "\n"
    (source / "noko-plugin.toml").write_text(full)
    w.write([w.record("fixture", source, enabled=False)])
    w.ok("", "enable", "fixture")
    (source / "noko-plugin.toml").write_text(full + "\n")
    unusable("size limit")
    (source / "noko-plugin.toml").write_text(MANIFEST.format("fixture"))
    missing = w.record("fixture", source, root_path=str(w.base / "gone"), source_uri=(w.base / "gone").as_uri())
    w.write([missing])
    w.refused("enable", "fixture", say="registration changed")
    w.ok("", "disable", "fixture")


def documents(scratch, binary, label):
    w = World(scratch, binary, label + "-docs")
    w.make_store()
    source = w.source("src", "fixture")
    good = w.record("fixture", source)
    index = w.write([good])
    base = index.read_bytes()
    text = base.decode()

    def bad(data, say="invalid plugin registry document"):
        private_file(index, data)
        for args in (["list"], ["disable", "fixture"], ["log", "fixture"]):
            w.refused(*args, say=say)

    bad(text.replace('"version":1', '"version":2'), say="unsupported plugin registry version")
    bad(text + CANARY)
    bad(text.replace('"enabled":true', '"enabled":true,"enabled":true'))
    bad(text.replace('"binary_digests":{}', '"binary_digests":{"a":"%s","a":"%s"}' % ("a" * 64, "a" * 64)))
    bad(text.replace('"enabled":true', f'"enabled":true,"{CANARY}":1'))
    bad(text.replace('"enabled":true', '"enabled":1'))
    bad(b"\xff" + base)
    for over in ({"id": "Bad"}, {"trust_tier": "Root"}, {"manifest_digest": "A" * 64},
                 {"installed_at": "2026-01-01T00:00:00Z"}, {"updated_at": "yesterday"},
                 {"root_path": str(source) + "/../src"}, {"root_path": "/"},
                 {"source_uri": "file:///elsewhere"}, {"source_kind": "Installed"},
                 {"source_uri": f"https://u:{CANARY}@example.invalid/", "source_kind": "Installed",
                  "root_path": str(w.store() / "installed" / "fixture")},
                 {"root_path": "/" + "a" * 4096, "source_uri": "file:///" + "a" * 4096},
                 {"source_uri": "https://example.invalid/" + "a" * 4096, "source_kind": "Installed",
                  "root_path": str(w.store() / "installed" / "fixture")}):
        bad(json.dumps({"records": [dict(good, **over)], "version": 1}))
    for name in ORDER:
        if name not in ("binary_digests", "trust_tier", "trust_tier_migrated"):
            short = {k: v for k, v in good.items() if k != name}
            bad(json.dumps({"records": [short], "version": 1}))
    bad(json.dumps({"records": [good, good], "version": 1}))
    bad(json.dumps({"records": [good, dict(good, enabled=False)], "version": 1}))

    url = "https://example.invalid/"
    w.write([dict(good, source_kind="Installed", root_path=str(w.store() / "installed" / "fixture"),
                  source_uri=url + "a" * (4096 - len(url)))])
    w.ok("fixture\tenabled\n", "list")

    limit = 4 * 1024 * 1024
    private_file(index, base + b" " * (limit - len(base)))
    w.ok("fixture\tenabled\n", "list")
    bad(base + b" " * (limit - len(base) + 1), say="size limit")

    many = [dict(good, id=f"p{n:04d}") for n in range(4096)]
    w.write(many)
    r = w.run("list")
    check(r.returncode == 0 and r.stdout.count(b"\n") == 4096, "4096 records are accepted", repr(r.stderr))
    w.write(many + [dict(good, id="p4096")])
    w.refused("list", say="size limit")


def storage(scratch, binary, label):
    def fresh(name):
        w = World(scratch, binary, f"{label}-fs-{name}")
        w.make_store()
        source = w.source("src", "fixture")
        w.write([w.record("fixture", source)])
        private_dir(w.store() / "logs" / "fixture")
        private_file(w.store() / "logs" / "fixture" / "plugin.jsonl", "{}\n")
        return w

    def unsafe(name, damage, ops=("list", "disable", "log")):
        w = fresh(name)
        damage(w, w.store())
        for op in ops:
            before_args = [op] if op == "list" else [op, "fixture"]
            w.refused(*before_args)

    def symlinked(w, path):
        moved = w.base / "moved"
        os.rename(path, moved)
        os.symlink(moved, path)

    def replaced_by_fifo(path):
        path.unlink()
        os.mkfifo(path, 0o600)

    def acl(path):
        subprocess.run(["/bin/chmod", "+a", "everyone allow read", str(path)], check=True)

    unsafe("index-mode", lambda w, s: os.chmod(s / "registry.json", 0o644))
    unsafe("lock-mode", lambda w, s: os.chmod(s / ".registry.lock", 0o660))
    unsafe("store-mode", lambda w, s: os.chmod(s, 0o755))
    unsafe("subdir-mode", lambda w, s: os.chmod(s / "state", 0o755))
    unsafe("no-lock", lambda w, s: (s / ".registry.lock").unlink())
    unsafe("no-installed", lambda w, s: (s / "installed").rmdir())
    unsafe("index-hardlink", lambda w, s: os.link(s / "registry.json", w.base / "second"))
    unsafe("index-symlink", lambda w, s: symlinked(w, s / "registry.json"))
    unsafe("lock-symlink", lambda w, s: symlinked(w, s / ".registry.lock"))
    unsafe("store-symlink", lambda w, s: symlinked(w, s))
    unsafe("parent-symlink", lambda w, s: symlinked(w, s.parent))
    unsafe("index-fifo", lambda w, s: replaced_by_fifo(s / "registry.json"))
    unsafe("lock-fifo", lambda w, s: replaced_by_fifo(s / ".registry.lock"))
    unsafe("index-acl", lambda w, s: acl(s / "registry.json"))
    unsafe("store-acl", lambda w, s: acl(s))
    unsafe("manifest-symlink", lambda w, s: symlinked(w, w.base / "src" / "noko-plugin.toml"), ops=("enable",))
    unsafe("manifest-writable", lambda w, s: os.chmod(w.base / "src" / "noko-plugin.toml", 0o666), ops=("enable",))
    every = ("list", "enable", "disable", "log")
    unsafe("journal", lambda w, s: private_file(s / ".installed-transaction.json", CANARY), ops=every)
    unsafe("journal-dir", lambda w, s: private_dir(s / ".installed-transaction.json"), ops=every)
    unsafe("log-mode", lambda w, s: os.chmod(s / "logs" / "fixture" / "plugin.jsonl", 0o644), ops=("log",))
    unsafe("log-parent", lambda w, s: os.chmod(s / "logs" / "fixture", 0o755), ops=("log",))
    unsafe("log-symlink", lambda w, s: symlinked(w, s / "logs" / "fixture" / "plugin.jsonl"), ops=("log",))

    w = fresh("log")
    log = w.store() / "logs" / "fixture" / "plugin.jsonl"
    private_file(log, json.dumps({"token": CANARY, "nested": {"list": [CANARY]}}) + "\n"
                 + '{"escaped":"\\u0063anary-7f3a"}\n')
    r = w.ok("[redacted]\n[redacted]\n", "log", "fixture")
    check(r.stderr == b"", "a redacted log is quiet")
    private_file(log, b"")
    w.ok("", "log", "fixture")
    for data in ("{}\n" + CANARY + "\n", "{}\n{\"a\":\"" + CANARY, "{}\n[]\n", "{}\n\n",
                 '{"a":1,"a":2}\n', b"{}\n" * (2 * 1024 * 1024)):
        private_file(log, data)
        w.refused("log", "fixture")
    line = '{"a":"' + "x" * 4087 + '"}\n'
    full = line * 1024
    check(len(full) == 4 * 1024 * 1024, "log fixture sits at the size limit")
    private_file(log, full)
    w.ok("[redacted]\n" * 1024, "log", "fixture")
    private_file(log, full[:-1] + " \n")
    w.refused("log", "fixture", say="size limit")
    log.unlink()
    w.refused("log", "fixture", say="invalid plugin log")


def concurrency(scratch, binary, label):
    w = World(scratch, binary, label + "-locks")
    w.make_store()
    source = w.source("src", "fixture")
    names = [f"p{n}" for n in range(8)]
    w.write([w.record(n, source) for n in names])
    lock = os.open(w.store() / ".registry.lock", os.O_RDWR)
    try:
        fcntl.flock(lock, fcntl.LOCK_SH)
        r = w.run("list")
        check(r.returncode == 0, "readers share the lock", repr(r.stderr))
        writers = [w.popen("disable", n) for n in names]
        time.sleep(0.5)
        check(all(p.poll() is None for p in writers), "writers wait for the shared holder")
        fcntl.flock(lock, fcntl.LOCK_UN)
        for p in writers:
            p.communicate(timeout=60)
            check(p.returncode == 0, "concurrent writer succeeds")
        check(not any(r["enabled"] for r in w.read().values()), "no concurrent change is lost")
        fcntl.flock(lock, fcntl.LOCK_EX)
        reader = w.popen("list")
        time.sleep(0.3)
        check(reader.poll() is None, "a reader waits for an exclusive holder")
        fcntl.flock(lock, fcntl.LOCK_UN)
        reader.communicate(timeout=60)
        check(reader.returncode == 0, "the waiting reader succeeds")
    finally:
        os.close(lock)
    # Competing requests on one record serialize. A clock step could only refuse.
    words = ["enable", "disable"] * 6
    racers = [(word, w.popen(word, "p0")) for word in words]
    # p0 has a data-only manifest for another ID, so enable is a mismatch.
    for word, p in racers:
        _, err = p.communicate(timeout=60)
        if word == "disable":
            check(p.returncode == 0, "competing disable succeeds", repr(err))
        else:
            check(p.returncode == 1 and b"registration changed" in err, "competing enable is refused", repr(err))
    check(not w.read()["p0"]["enabled"], "competing result is a whole document")
    own = w.source("own", "solo")
    w.write([w.record("solo", own)])
    racers = [w.popen(word, "solo") for word in words]
    for p in racers:
        _, err = p.communicate(timeout=60)
        check(p.returncode == 0, "serialized toggles all succeed", repr(err))
    check(set(w.read()) == {"solo"}, "serialized toggles keep the document")
    check(not list(w.store().glob(".registry.stage.*")), "no staging file remains")


LIFECYCLE_USAGE = (
    "noko plugin: error: usage: noko plugin {list [--output text|json]|enable <id>|disable <id>|log <id>|install <dir>"
    "|link <dir>|unlink <id>|uninstall <id>|update <id> <dir>|trust <id> --tier read|write|emit|search [query]}"
    " [--trust write|emit] [--yes] [--scope user|project] [--working-dir DIR]\n"
)
POLICY_USAGE = ("usage: noko plugin config-dir ID | config show|deny RULE|allow RULE|set-auto-install on|off|"
                "set-sandbox true|false [--release ID]|set-egress --release ID --clear|--allow-host HOST..."
                " [--scope user|project] [--working-dir DIR]\n")


def family(scratch, binary, label):
    """Both exact `plugin` owners answer in one world, with their own status and streams."""
    w = World(scratch, binary, label + "-family")
    w.make_store()
    w.write([w.record("fixture", w.source("src", "fixture"))])
    private_dir(w.store() / "logs" / "fixture")
    private_file(w.store() / "logs" / "fixture" / "plugin.jsonl", "{}\n")

    def exact(args, code=0, out="", err=""):
        r = w.run(*args)
        got = (r.returncode, r.stdout, r.stderr)
        check(got == (code, out.encode(), err.encode()), f"family {args}", repr(got))

    def rejected(args, code, err):
        before = snapshot(w.base)
        exact(args, code=code, err=err)
        check(snapshot(w.base) == before, f"family {args} changes nothing")

    exact(["list"], out="fixture\tenabled\n")
    exact(["disable", "fixture"])
    exact(["list"], out="fixture\tdisabled\n")
    exact(["enable", "fixture"])
    exact(["list"], out="fixture\tenabled\n")
    exact(["log", "fixture"], out="[redacted]\n")
    before = snapshot(w.base)
    exact(["config-dir", "fixture"], out=f"{w.store()}/config/fixture\n")
    check(snapshot(w.base) == before, "family config-dir changes nothing on a complete store")
    exact(["config", "deny", "writer"])
    exact(["config", "show"], out='[plugin.exec]\ndenied_commands = ["writer"]\n\n')
    for args in (["enable"], ["disable"], ["log"], ["list", "--output", "yaml"]):
        rejected(args, 2, LIFECYCLE_USAGE)
    for args in (["config-dir"], ["config"], ["config", "wipe"], ["config", "deny"],
                 ["config", "show", "--scope", "shared"]):
        rejected(args, 2, POLICY_USAGE)
    rejected(["config", "deny", "a;b"], 1, "invalid denied command rule\n")


def main():
    groups = {g.__name__: g for g in (lifecycle, admission, documents, storage, concurrency, family)}
    args = sys.argv[1:]
    only = []
    while args[:1] == ["--only"]:
        if len(args) < 2 or args[1] not in groups:
            print(f"unknown group, known: {' '.join(groups)}", file=sys.stderr)
            sys.exit(2)
        only.append(args[1])
        args = args[2:]
    if len(args) < 2:
        sys.exit("usage: check.py [--only NAME] SCRATCH_DIR NOKO [NOKO...]")
    scratch = pathlib.Path(os.path.realpath(args[0]))
    binaries = [pathlib.Path(p).resolve() for p in args[1:]]
    for n, binary in enumerate(binaries):
        root = private_dir(scratch / f"bin{n}")
        for name in only or groups:
            groups[name](root, binary, "g")
    print(f"checked={checked} failures={len(failures)}")
    sys.exit(1 if failures else 0)


main()
