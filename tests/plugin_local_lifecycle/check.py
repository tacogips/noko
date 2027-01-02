"""Drive the built noko executable through install, link, update and trust.

usage: check.py SCRATCH_DIR NOKO [NOKO...]

Every step is a fresh process over synthetic private stores and inert sources
below SCRATCH_DIR. Documents and digests are checked independently.
"""
import hashlib
import json
import os
import pathlib
import stat
import subprocess
import sys

CANARY = "canary-9d21"
JOURNAL = ".installed-transaction.json"
failures = []
checked = 0

# The retained bindings of a5e62e1a catalog/data.rs, projected to plugin IDs.
OFFICIAL = ["anydoc", "gmail", "google-analytics", "google-documents", "google-service",
            "notion", "wrike", "x", "youtube"]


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


def manifest(ident, version="1.0.0", actions=("run",)):
    text = f"id='{ident}'\nname='Fixture'\nversion='{version}'\n"
    return text + "".join(f"[[actions]]\nname='{a}'\n" for a in actions)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


class World:
    def __init__(self, scratch, binary, label):
        self.bin = binary
        self.base = private_dir(scratch / label)
        self.home = private_dir(self.base / "home dir")
        self.work = private_dir(self.base / "work")

    def source(self, name, ident="fixture", text=None, **kw):
        path = self.base / name
        if not path.exists():
            private_dir(path)
        target = path / "noko-plugin.toml"
        target.write_text(text if text is not None else manifest(ident, **kw))
        os.chmod(target, 0o600)
        return path

    def store(self, scope="user"):
        return (self.home if scope == "user" else self.work) / ".noko" / "plugins"

    def records(self, scope="user"):
        doc = json.loads((self.store(scope) / "registry.json").read_bytes())
        check(list(doc) == ["records", "version"] and doc["version"] == 1, "document shape")
        return {r["id"]: r for r in doc["records"]}

    def run(self, *args, cwd=None):
        env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home)}
        return subprocess.run([str(self.bin), "plugin", *args], cwd=str(cwd or self.work), env=env,
                              capture_output=True, timeout=60)

    def ok(self, out, *args, cwd=None):
        r = self.run(*args, cwd=cwd)
        check(r.returncode == 0 and r.stdout == out.encode() and r.stderr == b"", f"{args} succeeds quietly",
              f"rc={r.returncode} out={r.stdout[:200]!r} err={r.stderr[:200]!r}")

    def refused(self, *args, code=1, say=None, cwd=None):
        before = snapshot(self.base)
        r = self.run(*args, cwd=cwd)
        check(r.returncode == code and r.stdout == b"", f"{args} is refused with {code}",
              f"rc={r.returncode} out={r.stdout[:200]!r} err={r.stderr[:200]!r}")
        check(0 < len(r.stderr) < 600, f"{args} gives a bounded diagnostic")
        check(CANARY.encode() not in r.stderr and str(self.base).encode() not in r.stderr,
              f"{args} echoes no input or path", repr(r.stderr))
        if say:
            check(say.encode() in r.stderr, f"{args} reports {say!r}", repr(r.stderr))
        check(snapshot(self.base) == before, f"{args} has no side effect")


USER = ("--scope", "user")
PROJECT = ("--scope", "project")


def listed(version, source="installed", state="enabled", ident="fixture"):
    return f'[{{"name":"{ident}","source":"{source}","state":"{state}","version":"{version}"}}]\n'


def round_trip(scratch, binary, label):
    w = World(scratch, binary, label + "-life")
    original = w.source("src one", actions=("zeta", "alpha"))
    nxt = w.source("next", version="2.0.0+build.5")
    for name in (".claude", ".config"):
        private_dir(w.home / name)
        (w.home / name / "settings.json").write_text(CANARY)
    settings = [snapshot(w.home / name) for name in (".claude", ".config")]
    sources = [snapshot(original), snapshot(nxt)]
    w.ok("", "install", str(original), *USER)
    check([snapshot(original), snapshot(nxt)] == sources, "install leaves every source alone")
    record = w.records()["fixture"]
    copy = w.store() / "installed" / "fixture" / "noko-plugin.toml"
    check(copy.read_bytes() == (original / "noko-plugin.toml").read_bytes(), "install copies the exact bytes")
    check(stat.S_IMODE(os.lstat(copy).st_mode) == 0o600 and os.lstat(copy).st_nlink == 1, "copy is private")
    check(record["source_kind"] == "Installed" and record["root_path"] == str(copy.parent), "installed record")
    check(record["source_uri"] == original.as_uri(), "source URI is the original directory", record["source_uri"])
    check(record["manifest_digest"] == sha(original / "noko-plugin.toml"), "digest covers the whole manifest")
    check(record["trust_tier"] == "Read" and record["enabled"] is True and record["binary_digests"] == {},
          "baseline row")
    check(record["installed_at"] == record["updated_at"], "matching timestamps")
    w.ok(listed("1.0.0"), "list", "--output", "json", *USER)
    w.refused("install", str(original), *USER, say="already registered")
    w.refused("link", str(original), *USER, say="already registered")
    w.refused("unlink", "fixture", *USER, say="kind")

    # The copy needs no original.
    (original / "noko-plugin.toml").unlink()
    original.rmdir()
    w.ok(listed("1.0.0"), "list", "--output", "json", *USER)
    for name in ("config", "state", "logs"):
        private_dir(w.store() / name / "kept")
        (w.store() / name / "kept" / "data").write_text(CANARY)

    w.ok("", "trust", "fixture", "--tier", "write", "--yes", *USER)
    check(w.records()["fixture"]["trust_tier"] == "Write", "explicit elevation")
    kept = snapshot(w.base)
    w.ok("", "trust", "fixture", "--tier=write", "--yes", *USER)
    check(snapshot(w.base) == kept, "repeated trust writes nothing")
    w.ok("", "disable", "fixture", *USER)
    before = w.records()["fixture"]
    w.ok("", "update", "fixture", str(nxt), *USER)
    after = w.records()["fixture"]
    check(after["trust_tier"] == "Read", "update drops the old approval")
    check(after["enabled"] is False and after["installed_at"] == before["installed_at"], "update preserves state")
    check(after["updated_at"] != before["updated_at"] and after["source_uri"] == nxt.as_uri(), "update refreshes")
    check(after["manifest_digest"] == sha(copy) == sha(nxt / "noko-plugin.toml"), "update replaces the copy")
    w.ok("", "update", "fixture", "--trust", "emit", str(nxt), "--yes", *USER)
    check(w.records()["fixture"]["trust_tier"] == "Emit", "fresh confirmation elevates")
    w.ok("", "update", "fixture", str(nxt), *USER)
    check(w.records()["fixture"]["trust_tier"] == "Read", "identical content still resets")
    w.ok("", "trust", "fixture", "--tier", "emit", "--yes", *USER)
    w.ok("", "trust", "fixture", "--tier", "read", "--yes", *USER)

    suppressed = w.store() / "auto-install-suppressed.json"
    suppressed.write_text("[]\n")
    os.chmod(suppressed, 0o600)
    w.ok("", "uninstall", "fixture", *USER)
    check(w.records() == {} and not copy.parent.exists(), "uninstall removes the row and copy")
    check(suppressed.read_text() == "[]\n" and nxt.exists(), "source and suppression are kept")
    for name in ("config", "state", "logs"):
        check((w.store() / name / "kept" / "data").read_text() == CANARY, f"{name} data is kept")
    check(not list(w.store().glob(".*stage*")) and not (w.store() / JOURNAL).exists()
          and os.listdir(w.store() / "installed") == [], "no transaction debris")
    w.refused("uninstall", "fixture", *USER, say="not registered")
    check([snapshot(w.home / name) for name in (".claude", ".config")] == settings, "global settings are untouched")


def links_and_scopes(scratch, binary, label):
    w = World(scratch, binary, label + "-link")
    source = w.source("src")
    w.ok("", "link", str(source), "--trust=write", "--yes", *USER)
    record = w.records()["fixture"]
    check(record["source_kind"] == "Linked" and record["root_path"] == str(source)
          and record["source_uri"] == source.as_uri() and record["trust_tier"] == "Write", "linked record")
    check(os.listdir(w.store() / "installed") == [], "link creates no copy")
    w.refused("uninstall", "fixture", *USER, say="kind")
    w.refused("update", "fixture", str(source), *USER, say="kind")
    # The same ID in an independent project store, with a relative source.
    w.ok("", "install", "src", *PROJECT, "--working-dir", str(w.work), cwd=w.base)
    check(w.records("project")["fixture"]["source_kind"] == "Installed", "project scope is independent")
    check(w.records()["fixture"] == record, "user store is untouched")

    # Same version with a different action name.
    w.source("src", actions=("walk",))
    for args in (["trust", "fixture", "--tier", "emit", "--yes"], ["trust", "fixture", "--tier", "write", "--yes"],
                 ["enable", "fixture"]):
        w.refused(*args, *USER, say="registration changed")
    w.source("src", version="1.0.1")
    w.refused("trust", "fixture", "--tier", "emit", "--yes", *USER, say="registration changed")
    w.refused("trust", "fixture", "--tier", "write", "--yes", *USER, say="registration changed")
    w.refused("enable", "fixture", *USER, say="registration changed")
    (source / "noko-plugin.toml").unlink()
    source.rmdir()
    kept = snapshot(w.work)
    w.ok("", "unlink", "fixture", *USER)
    check(w.records() == {} and snapshot(w.work) == kept, "a broken link is removable")

    longest = "a" * 64
    other = w.source("longest", longest, actions=("other-action",))
    pinned = snapshot(other)
    w.ok("", "link", "--yes", "--scope", "user", "--trust=emit", str(other))
    check(w.records()[longest]["trust_tier"] == "Emit", "options may lead the source")
    w.ok("", "unlink", longest, *USER)
    check(w.records() == {} and snapshot(other) == pinned, "link and unlink never touch the source")


def refusals(scratch, binary, label):
    w = World(scratch, binary, label + "-refuse")
    good = w.source("good")

    def admission(path, say="not eligible"):
        for verb in ("install", "link"):
            w.refused(verb, str(path), *USER, say=say)

    # A refusal never creates a store.
    w.refused("install", str(good), "--trust", "write", *USER, say="--yes")
    w.refused("link", str(good), "--trust", "emit", *USER, say="--yes")
    for args in (["install", str(good)], ["link", str(good)], ["unlink", "fixture"],
                 ["install", str(good), "--trust", "read", *USER], ["trust", "fixture", *USER],
                 ["install", str(good), "--", *USER], ["update", "--yes", "fixture", str(good), *USER],
                 ["search", "a", "b"], ["search", "--" + CANARY], ["install", *USER],
                 ["install", str(good), *USER, *PROJECT], ["install", str(good), "--yes", "--yes", *USER],
                 ["install", str(good), "--tier", "write", "--yes", *USER],
                 ["install", str(good), "--output", "json", *USER],
                 ["trust", "fixture", "--trust", "write", "--yes", *USER],
                 ["unlink", "fixture", "--yes", *USER], ["uninstall", "fixture", CANARY, *USER]):
        w.refused(*args, code=2, say="usage")
    for verb in ("unlink", "uninstall"):
        w.refused(verb, "fixture", *USER, say="not registered")
    w.refused("trust", "fixture", "--tier", "write", "--yes", *USER, say="not registered")
    w.refused("update", "fixture", str(good), *USER, say="not registered")
    w.refused("unlink", "../" + CANARY, *USER, say="invalid plugin ID")
    check(not (w.home / ".noko").exists() and not (w.work / ".noko").exists(), "no store was created")

    admission(w.base / CANARY)
    admission(str(w.base) + "/good/../good")
    admission(w.home)
    admission(w.work)
    admission(w.base)
    admission("/")
    open_mode = w.source("open-mode")
    os.chmod(open_mode, 0o755)
    admission(open_mode)
    readable = w.source("readable")
    os.chmod(readable / "noko-plugin.toml", 0o644)
    admission(readable)
    extra = w.source("extra")
    (extra / CANARY).write_text("x")
    admission(extra)
    hard = w.source("hard")
    os.link(hard / "noko-plugin.toml", w.base / "second-name")
    admission(hard)
    linked = w.base / "alias"
    os.symlink(good, linked)
    admission(linked)
    upper = w.base / "GOOD"
    if upper.exists():
        admission(upper)
    acl = w.source("acl")
    subprocess.run(["/bin/chmod", "+a", "everyone allow read", str(acl)], check=True)
    admission(acl)
    private_dir(w.home / ".claude")
    settings = private_dir(w.home / ".claude" / "p")
    (settings / "noko-plugin.toml").write_text(manifest("fixture"))
    os.chmod(settings / "noko-plugin.toml", 0o600)
    admission(settings)
    for n, text in enumerate((manifest("fixture") + "[[commands]]\nname='x'\n",
                              manifest("fixture", actions=("a", "a")),
                              "id='fixture'\nname='F'\nversion='1'\n",
                              manifest("fixture") + "executable='x'\n")):
        admission(w.source(f"bad{n}", text=text), say="unsupported checks")
    admission(w.source("long-id", "a" * 65), say="unsupported checks")
    admission(w.source("huge", text=manifest("fixture") + "#" * (16 * 1024 * 1024)), say="size limit")
    check(not (w.home / ".noko").exists(), "refused admission creates nothing")

    w.ok("", "install", str(good), *USER)
    other = w.source("other", "other")
    w.refused("update", "fixture", str(other), *USER, say="registration changed")
    w.refused("install", str(w.store() / "installed" / "fixture"), *USER, say="not eligible")
    w.refused("link", str(w.store()), *USER, say="not eligible")
    w.refused("list", "--scope", "project", "--working-dir", str(w.base / CANARY), say="caller directory")
    w.refused("link", str(other), *PROJECT, "--working-dir", str(w.home), say="caller directory")

    # Hidden rows occupy their ID and are never a target.
    index = w.store() / "registry.json"
    original = index.read_bytes()
    doc = json.loads(original)
    doc["records"][0]["trust_tier"] = None
    index.write_text(json.dumps(doc, separators=(",", ":")) + "\n")
    w.refused("install", str(good), *USER, say="already registered")
    w.refused("uninstall", "fixture", *USER, say="not registered")
    w.refused("trust", "fixture", "--tier", "write", "--yes", *USER, say="not registered")
    # Release evidence is never consumed.
    doc = json.loads(original)
    doc["records"][0]["source_uri"] = "https://example.invalid/release"
    index.write_text(json.dumps(doc, separators=(",", ":")) + "\n")
    w.refused("uninstall", "fixture", *USER, say="not registered locally")
    w.refused("update", "fixture", str(good), *USER, say="not registered locally")
    w.refused("trust", "fixture", "--tier", "write", "--yes", *USER, say="not registered locally")
    doc = json.loads(original)
    doc["records"][0]["binary_digests"] = {"/fx/run": "a" * 64}
    index.write_text(json.dumps(doc, separators=(",", ":")) + "\n")
    w.refused("trust", "fixture", "--tier", "write", "--yes", *USER, say="not registered locally")
    index.write_bytes(original)

    # Managed drift blocks use, replacement and removal.
    copy = w.store() / "installed" / "fixture" / "noko-plugin.toml"
    saved = copy.read_bytes()
    for drifted in (manifest("fixture", version="1.0.1"), manifest("fixture", actions=("walk",))):
        copy.write_text(drifted)
        for args in (["trust", "fixture", "--tier", "write", "--yes"], ["update", "fixture", str(good)],
                     ["uninstall", "fixture"], ["enable", "fixture"]):
            w.refused(*args, *USER, say="registration changed")
    copy.write_bytes(saved)
    doc = json.loads(original)
    doc["records"][0]["updated_at"] = "2999-01-01T00:00:00Z"
    index.write_text(json.dumps(doc, separators=(",", ":")) + "\n")
    w.refused("update", "fixture", str(good), *USER, say="older than the registration")
    index.write_bytes(original)
    journal = w.store() / JOURNAL
    journal.write_text(CANARY)
    os.chmod(journal, 0o600)
    for args in (["uninstall", "fixture"], ["update", "fixture", str(good)], ["link", str(other)],
                 ["trust", "fixture", "--tier", "write", "--yes"], ["list"], ["enable", "fixture"],
                 ["disable", "fixture"], ["log", "fixture"]):
        w.refused(*args, *USER, say="recovery is required")
    journal.unlink()
    w.ok("", "uninstall", "fixture", *USER)

    partial = World(scratch, binary, label + "-partial")
    private_dir(partial.home / ".noko")
    private_dir(partial.home / ".noko" / "plugins")
    partial.refused("install", str(partial.source("src")), *USER, say="unsafe")


def protected(scratch, binary, label):
    w = World(scratch, binary, label + "-protected")
    roots = [w.home / name for name in (".noko", ".claude", ".codex", ".gemini", ".config", ".ssh")]
    for root in [*roots, w.work / ".noko"]:
        private_dir(root)
        inside = w.source(str((root / "p").relative_to(w.base)))
        for verb in ("install", "link"):
            for path in (root, inside):
                w.refused(verb, str(path), *USER, say="not eligible")
    check(not (w.home / ".noko" / "plugins").exists(), "protected sources create no store")


def unwritable_output(scratch, binary, label):
    w = World(scratch, binary, label + "-output")
    env = {"PATH": "/usr/bin:/bin", "HOME": str(w.home)}
    sink = w.base / "read-only"
    sink.write_bytes(b"")

    def failing(stdout, what):
        r = subprocess.run([str(w.bin), "plugin", "search"], cwd=str(w.work), env=env, stdout=stdout,
                           stderr=subprocess.PIPE, timeout=60)
        check(r.returncode == 1, f"search fails on {what}", f"rc={r.returncode} err={r.stderr[:200]!r}")

    with sink.open("rb") as handle:
        failing(handle, "a read-only stream")
    reader, writer = os.pipe()
    os.close(reader)
    try:
        failing(writer, "a closed pipe")
    finally:
        os.close(writer)


def concurrency(scratch, binary, label):
    w = World(scratch, binary, label + "-race")
    names = [f"p{n}" for n in range(6)]
    env = {"PATH": "/usr/bin:/bin", "HOME": str(w.home)}

    def together(commands):
        running = [subprocess.Popen([str(w.bin), "plugin", *args, *USER], cwd=str(w.work), env=env,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE) for args in commands]
        for process, args in zip(running, commands):
            out, err = process.communicate(timeout=60)
            check(process.returncode == 0 and out == b"" and err == b"", f"concurrent {args[0]} succeeds",
                  repr(err))

    # Every writer may be the one that initializes the missing store.
    together([["install", str(w.source(name, name))] for name in names])
    check(sorted(w.records()) == names, "no concurrent install is lost")
    together([["uninstall", name] for name in names])
    check(w.records() == {}, "no concurrent removal is lost")
    check(sorted(os.listdir(w.home)) == [".noko"] and os.listdir(w.home / ".noko") == ["plugins"],
          "no initialization debris")


def search(scratch, binary, label):
    w = World(scratch, binary, label + "-search")

    def compact(ids):
        return json.dumps({"plugins": ids}, separators=(",", ":")) + "\n"

    w.ok("".join(f"{i}\n" for i in OFFICIAL), "search")
    w.ok(compact(OFFICIAL), "search", "--output", "json")
    w.ok("gmail\n", "search", "gmail")
    w.ok("google-documents\n", "search", "documents")
    w.ok(compact([i for i in OFFICIAL if "google" in i]), "search", "--output", "json", "google")
    w.ok("", "search", "Gmail")
    w.ok(compact([]), "search", CANARY, "--output", "json")
    check(os.listdir(w.home) == [] and os.listdir(w.work) == [], "search opens no store")


def main():
    scratch = pathlib.Path(os.path.realpath(sys.argv[1]))
    binaries = [pathlib.Path(p).resolve() for p in sys.argv[2:]]
    if not binaries:
        sys.exit("no binary given")
    for n, binary in enumerate(binaries):
        root = private_dir(scratch / f"owned{n}")
        for group in (round_trip, links_and_scopes, refusals, protected, concurrency, search, unwritable_output):
            group(root, binary, "g")
    print(f"checked={checked} failures={len(failures)}")
    sys.exit(1 if failures else 0)


main()
