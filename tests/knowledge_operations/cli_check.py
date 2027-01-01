"""Real ordinary `noko knowledge` processes with a fresh private HOME.

Usage: cli_check.py NOKO FAULT_NOKO INSPECTOR SCRATCH

FAULT_NOKO is the same program built to fail before the search head rename.
INSPECTOR is tests/knowledge_operations/inspect. SCRATCH is a private directory
with every link resolved. Every process reopens the store. Fixtures are
synthetic and nothing outside SCRATCH is written.
"""
import hashlib
import json
import os
import subprocess
import sys

BIN, INSPECT = (os.path.abspath(sys.argv[index]) for index in (1, 3))
FAULT = os.path.abspath(sys.argv[2]) if sys.argv[2] != "-" else None
ROOT = os.path.realpath(sys.argv[4])
MIB = 1024 * 1024
BODY_LIMIT = 16 * MIB
ROOT_PARTS = (".noko", "nokoapp", "knowledge")
# An ordinary user's umask, set explicitly so a stricter caller cannot hide
# files that are published readable by others.
ORDINARY_UMASK = 0o022
PRIVATE_FILE_MODE = 0o600
SHARED_FILE_MODE = 0o644
COUNT = [0]
SERIAL = [0]


def check(cond, what):
    COUNT[0] += 1
    if not cond:
        sys.exit("FAIL: " + what)


def mkdir(path):
    os.mkdir(path, 0o700)
    os.chmod(path, 0o700)
    return path


def key(ident):
    return f"note:{ident:020d}"


def write(path, data):
    with open(path, "wb") as handle:
        handle.write(data)
    os.chmod(path, 0o600)
    return path


def tree(path):
    out = {}
    for base, dirs, files in os.walk(path):
        for name in dirs + files:
            if name.endswith(("-wal", "-shm", "-journal")):
                continue
            full = os.path.join(base, name)
            digest = ""
            if os.path.isfile(full) and not os.path.islink(full):
                with open(full, "rb") as handle:
                    digest = hashlib.sha256(handle.read()).hexdigest()
            out[os.path.relpath(full, path)] = (os.lstat(full).st_mode, digest)
    return out


class Profile:
    def __init__(self, name):
        SERIAL[0] += 1
        base = mkdir(os.path.join(ROOT, f"{name}.{SERIAL[0]}"))
        self.home = mkdir(os.path.join(base, "home"))
        self.cwd = mkdir(os.path.join(base, "cwd"))
        self.root = os.path.join(self.home, *ROOT_PARTS)
        self.store = os.path.join(self.root, "store")
        self.index = os.path.join(self.root, "index")

    def run(self, *args, stdin=None, binary=BIN, env=None, umask=-1):
        environment = {"PATH": "/usr/bin:/bin", "HOME": self.home} if env is None else env
        streams = {"input": stdin} if stdin is not None else {"stdin": subprocess.DEVNULL}
        return subprocess.run([binary, *args], cwd=self.cwd, env=environment, timeout=300, umask=umask,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, **streams)

    def know(self, *args, **options):
        return self.run("knowledge", *args, **options)

    def ok(self, *args, **options):
        done = self.know(*args, **options)
        check(done.returncode == 0 and done.stderr == b"", f"{args[:3]} failed {done.returncode} {done.stderr[:200]!r}")
        return done.stdout.decode()

    def refused(self, args, name=None, code=1, **options):
        done = self.know(*args, **options)
        prefix = b"noko knowledge: error: "
        check(done.returncode == code, f"{args[:4]} exit {done.returncode} not {code} {done.stderr[:200]!r}")
        check(done.stdout == b"", f"{args[:4]} wrote output on failure")
        check(done.stderr.startswith(prefix) and done.stderr.count(b"\n") == 1, f"{args[:4]} error line {done.stderr[:200]!r}")
        if name is not None:
            check(done.stderr == prefix + name.encode() + b"\n", f"{args[:4]} reported {done.stderr!r} not {name}")

    def add(self, body, *extra, library="lib", notebook="book"):
        out = self.ok("add", "--library", library, "--notebook", notebook, "--stdin", *extra, stdin=body.encode())
        return int(out.split(" ", 1)[0])

    def show(self, ident):
        return json.loads(self.ok("show", str(ident), "--output", "json"))

    def listed(self, *filters):
        notes = json.loads(self.ok("list", *filters, "--output", "json"))["notes"]
        return [int(n["id"]) for n in notes]

    def published_privately(self):
        modes = [os.lstat(os.path.join(base, name)).st_mode & 0o777
                 for base, _, files in os.walk(self.index) for name in files]
        check(modes != [] and all(mode == PRIVATE_FILE_MODE for mode in modes),
              f"index file modes {[oct(mode) for mode in modes]}")

    def search(self, query, *extra, **options):
        rows = json.loads(self.ok("search", query, "--output", "json", *extra, **options))["results"]
        for row in rows:
            check(isinstance(row["id"], str) and isinstance(row["score"], (int, float)), "hit types")
        return [row["id"] for row in rows]

    def inspect(self, *queries):
        done = subprocess.run([INSPECT, "report", self.store, self.index, *queries], cwd=self.cwd, timeout=300,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        check(done.returncode == 0, f"inspector failed {done.stderr[:300]!r}")
        return done.stdout.decode().splitlines()

    def seed(self, ident, category, body):
        done = subprocess.run([INSPECT, "seed", self.store, str(ident), category, "lib", "book", "topic:ops", body],
                              cwd=self.cwd, timeout=300, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        check(done.returncode == 0, f"seed failed {done.stderr[:300]!r}")


def fact(lines, name):
    values = [line.split(" ", 1)[1] for line in lines if line.startswith(name + " ")]
    check(len(values) == 1, f"one {name} fact")
    return int(values[0])


def hits(lines, mode, query):
    head = f"hits {mode} {query}"
    rows = [line for line in lines if line == head or line.startswith(head + " ")]
    check(len(rows) == 1, f"one hit line for {mode} {query}")
    return rows[0][len(head):].split()


def shapes():
    p = Profile("shapes")
    check(p.ok("list") == "", "empty text list")
    check(p.ok("list", "--output", "json") == '{"notes":[]}\n', "empty json list")
    check(p.search("nothing", umask=ORDINARY_UMASK) == [], "empty search")
    p.published_privately()
    check(p.ok("add", "--topic", "ops", "--stdin", "--notebook", "book", "--library", "lib",
               stdin=b"# Alpha\nbody words") == "1 Alpha\n", "add output")
    want = ('{"body_markdown":"# Alpha\\nbody words","category":"knowledge","id":"1","library":"lib",'
            '"notebook":"book","provenance":"Human","read_only":false,"revision":1,"tags":[],'
            '"title":"Alpha","topic":"topic:ops"}\n')
    check(p.ok("show", "--output", "json", "1") == want, "exact show json")
    check(p.ok("show", "1") == "1 Alpha\n# Alpha\nbody words\n", "exact show text")

    write(os.path.join(p.cwd, "two.md"), b"\n\nplain first line\nmore\n")
    check(p.ok("add", "--file", "./two.md", "--library", "other", "--notebook", "book", "--tag", "zeta:1",
               "--tag", "person:bo", "--tag", "person:bo") == "2 plain first line\n", "file add")
    two = p.show(2)
    check(two["topic"] is None, "topicless is null")
    check(two["tags"] == [["Person", "bo"], [{"Custom": "zeta"}, "1"]], f"tag shapes {two['tags']}")
    three = p.add("# key sk-abcdefgh12345678\ntext", "--topic", "topic:ops")
    check(three == 3, "monotonic ids")
    redacted = p.ok("show", "3", "--output", "json")
    check("abcdefgh12345678" not in redacted and json.loads(redacted)["title"] == "key [REDACTED]", "redaction")
    check(json.loads(redacted)["topic"] == "topic:ops", "topic prefixed once")

    p.seed(4, "chat-log", "# Transcript\nchatword")
    p.seed(5, "knowledge", "# System\nsystemword")
    four = p.show(4)
    check(four["category"] == "chat-log" and four["provenance"] == "System" and four["read_only"] is True, "chat log shape")
    check(p.listed() == [1, 2, 3, 4, 5], "list is complete and ordered")
    check(p.listed("--category", "chat-log") == [4], "chat-log filter")
    check(p.listed("--category", "knowledge") == [1, 2, 3, 5], "knowledge filter")
    check(p.listed("--library", "other") == [2], "library filter")
    check(p.listed("--notebook", "book", "--library", "lib", "--topic", "ops", "--category", "knowledge") == [1, 3, 5], "combined filters")
    check(p.listed("--library", "absent") == [], "empty match")
    check(p.ok("list", "--topic", "topic:ops", "--category", "chat-log") == "4 Transcript\n", "text list")
    check(p.search("chatword") == [key(4)], "chat log is searchable")
    check(p.search("plain") == [key(2)], "topicless note is searchable")
    check(p.search("plain", "--topic", "ops") == [], "topic filter before ranking")
    check(p.search("plain", "--class", "person") == [key(2)], "class filter")
    check(p.search("plain", "--class", "zeta") == [key(2)], "custom class filter")
    check(p.search("plain", "--class", "event") == [], "absent class")
    text = p.ok("search", "plain")
    check(text.startswith(key(2) + " ") and text.count("\n") == 1, "text hit line")

    for ident in (4, 5):
        p.refused(["update", str(ident), "--expected-revision", "1", "--stdin"], "protected", stdin=b"# no")
        p.refused(["attach", str(ident), "--file", "two.md"], "protected")
        p.refused(["link", str(ident), "1"], "protected")
    # Chat logs are not link targets. A protected knowledge note may be one,
    # because only the source changes.
    p.refused(["link", "1", "4"], "protected")
    p.refused(["show", "99"], "not-found")
    p.refused(["link", "1", "99"], "not-found")
    p.refused(["link", "1", "1"], "self-link")

    check(p.ok("link", "1", "2") == "", "link output")
    lines = p.inspect()
    check("edge 1 2" in lines and "edge 2 1" not in lines, "link is directed")
    payload = write(os.path.join(p.cwd, "blob.bin"), b"\x00\xffsynthetic")
    digest = hashlib.sha256(b"\x00\xffsynthetic").hexdigest()
    check(p.ok("attach", "--file", payload, "2") == digest + "\n", "attach prints the hash")
    revision = p.show(2)["revision"]
    check(p.ok("attach", "2", "--file", "blob.bin") == digest + "\n", "duplicate attach")
    check(p.show(2)["revision"] == revision, "duplicate attach changes nothing")
    write(os.path.join(p.cwd, "typed.bin"), b"typed")
    p.ok("attach", "1", "--media-type", "text/plain", "--file", "typed.bin")
    lines = p.inspect()
    check("binding 2 11 application/octet-stream" in lines, "default media type")
    check("binding 1 5 text/plain" in lines, "explicit media type")

    before = p.show(2)
    check(p.ok("update", "--stdin", "--expected-revision", str(before["revision"]), "2", stdin=b"# Renamed\nnext") == "2 Renamed\n", "update output")
    after = p.show(2)
    check(after["revision"] == before["revision"] + 1 and after["tags"] == before["tags"] and after["library"] == "other", "update keeps identity")
    check("edge 1 2" in p.inspect(), "update keeps links")

    done = p.run("search", "--knowledge", p.store, "--note-scope", "lib", "book", "topic:ops", "words", "--output", "json")
    check(done.returncode == 0, f"existing search consumer {done.stderr[:300]!r}")
    check([r["doc_key"] for r in json.loads(done.stdout)["results"]] == [key(1)], "existing search sees the same store")

    explicit_category(p)

    six = p.add("# Elsewhere\nplain elsewhere", "--topic", "other")
    check(p.listed("--topic", "other") == [six], "second topic filter")
    check(six not in p.listed("--topic", "ops"), "topics stay apart")
    check(p.search("elsewhere", "--topic", "other") == [key(six)], "second topic search")
    check(p.search("elsewhere", "--topic", "ops") == [], "second topic is excluded")


def explicit_category(p):
    scope = ["list", "--store", p.store, "--library", "lib", "--notebook", "book", "--topic", "topic:ops",
             "--output", "json"]

    def ids(*extra):
        done = p.know(*scope, *extra)
        check(done.returncode == 0 and done.stderr == b"", f"explicit list {extra} {done.stderr[:200]!r}")
        return [row["id"] for row in json.loads(done.stdout)["notes"]]

    check(ids() == ["1", "3"], "explicit default lists only writable knowledge notes")
    check(ids("--category", "knowledge") == ["1", "3"], "explicit knowledge category")
    check(ids("--category", "chat-log") == ["4"], "explicit chat-log category")
    check(ids("--category", "chat-log", "--limit", "1") == ["4"], "category filters before pagination")
    done = p.know(*scope, "--category", "notes")
    check(done.returncode == 2 and done.stdout == b"", "explicit unknown category")


def publication():
    p = Profile("publication")
    one = p.add("# One\noldterm shared", "--topic", "ops")
    two = p.add("# Two\nshared keepterm", "--topic", "ops")
    both = [key(one), key(two)]
    check(sorted(p.search("shared", umask=ORDINARY_UMASK)) == both, "both notes found")
    p.published_privately()
    first = p.inspect("oldterm", "newterm", "shared")
    check(fact(first, "generation") == 1 and fact(first, "index_version") == fact(first, "store_version"), "first publication")
    check(fact(first, "index_docs") == 2, "complete inventory")
    for mode in ("Literal", "Word"):
        check(hits(first, mode, "oldterm") == [key(one)] and hits(first, mode, "shared") == both, f"{mode} hits")
        check(f"held {mode} {key(one)} true" in first and f"held {mode} {key(two)} true" in first, f"{mode} inventory")
    check(f"fingerprint {key(one)} current" in first and f"fingerprint {key(two)} current" in first,
          "published fingerprints are current")
    snapshot = tree(p.index)
    for _ in range(2):
        check(sorted(p.search("shared")) == both, "repeated search")
    check(tree(p.index) == snapshot, "repeated search writes nothing")
    check(p.inspect("oldterm", "newterm", "shared") == first, "same facts after restart")

    # Narrowing applies only to files a build creates. A published database that
    # others can read is refused and left as found.
    for name in ("literal.db", "word.db"):
        database = os.path.join(p.index, "gen-1", name)
        os.chmod(database, SHARED_FILE_MODE)
        exposed = tree(p.index)
        p.refused(["search", "shared"], "search-unsafe")
        check(tree(p.index) == exposed, f"unsafe {name} is neither repaired nor replaced")
        os.chmod(database, PRIVATE_FILE_MODE)
    check(tree(p.index) == snapshot and sorted(p.search("shared")) == both, "private again is readable")

    check(p.ok("update", str(one), "--expected-revision", "1", "--stdin", stdin=b"# One\nnewterm shared") == "1 One\n", "replace")
    unsynced = p.inspect("oldterm", "newterm", "shared")
    check(tree(p.index) == snapshot and fact(unsynced, "generation") == 1, "update writes no index")
    check(f"fingerprint {key(one)} stale" in unsynced and f"fingerprint {key(two)} current" in unsynced,
          "only the updated note is stale before sync")
    check(p.search("newterm") == [key(one)] and p.search("oldterm") == [], "old posting removed")
    second = p.inspect("oldterm", "newterm", "shared")
    check(fact(second, "generation") == 2 and fact(second, "index_docs") == 2, "one new generation")
    check(f"fingerprint {key(one)} current" in second and f"fingerprint {key(two)} current" in second,
          "sync restores current fingerprints")
    for mode in ("Literal", "Word"):
        check(hits(second, mode, "oldterm") == [] and hits(second, mode, "newterm") == [key(one)], f"{mode} replaced")
        check(hits(second, mode, "shared") == both, f"{mode} has no duplicate keys")

    p.seed(3, "knowledge", "# Locked\nlockedterm")
    check(p.search("lockedterm") == [key(3)], "seeded note indexed")
    queries = ("newterm", "rejectedterm", "lockedterm")
    facts = p.inspect(*queries)
    store_bytes, index_bytes = tree(p.store), tree(p.index)
    p.refused(["update", str(one), "--expected-revision", "1", "--stdin"], "stale-revision", stdin=b"rejectedterm")
    p.refused(["update", "3", "--expected-revision", "1", "--stdin"], "protected", stdin=b"rejectedterm")
    p.refused(["update", "9", "--expected-revision", "1", "--stdin"], "not-found", stdin=b"rejectedterm")
    check(tree(p.store) == store_bytes and tree(p.index) == index_bytes, "rejections change no byte")
    check(p.search("rejectedterm") == [], "rejected text never indexed")
    check(p.inspect(*queries) == facts, "version, head and hits unchanged")

    if FAULT is not None:
        p.add("# Four\nfaultterm")
        before = p.inspect("faultterm")
        p.refused(["search", "faultterm"], binary=FAULT)
        after = p.inspect("faultterm")
        check(fact(after, "generation") == fact(before, "generation"), "prior generation intact")
        check(fact(after, "index_version") == fact(before, "index_version") < fact(after, "store_version"), "index stays old")
        check(hits(after, "Word", "faultterm") == [], "nothing unpublished is visible")
        check(p.search("faultterm") == [key(4)], "recovers")

        fresh = Profile("fault-first")
        fresh.add("# F\nfirstterm")
        fresh.refused(["search", "firstterm"], binary=FAULT)
        check("index missing" in fresh.inspect(), "no head after a failed first publication")
        check(fresh.search("firstterm") == [key(1)], "first publication recovers")

    damaged = 0
    for base, _, files in os.walk(p.index):
        if base == p.index:
            continue
        for name in files:
            full = os.path.join(base, name)
            mode = os.stat(full).st_mode & 0o777
            os.chmod(full, 0o600)
            with open(full, "ab") as handle:
                handle.write(b"damage")
            os.chmod(full, mode)
            damaged += 1
    check(damaged > 0, "found generation files")
    corrupt = tree(p.index)
    p.refused(["search", "shared"])
    check(tree(p.index) == corrupt, "corruption is never repaired")
    check(p.show(one)["revision"] == 2, "store still readable")


def limits():
    p = Profile("limits")
    for n in range(55):
        p.add(f"# N{n}\ncommonword")
    check(len(p.search("commonword")) == 20, "default limit")
    check(p.search("commonword") == [key(i) for i in range(1, 21)], "ties ordered by key")
    for limit, want in (("0", 1), ("1", 1), ("21", 21), ("50", 50), ("51", 50), ("18446744073709551615", 50)):
        check(len(p.search("commonword", "--limit", limit)) == want, f"limit {limit}")
    check(len(p.listed()) == 55, "list is not paginated")

    write(os.path.join(p.cwd, "exact"), b"x" * BODY_LIMIT)
    write(os.path.join(p.cwd, "over"), b"x" * (BODY_LIMIT + 1))
    q = Profile("sizes")
    q.add("# A\nb")
    q.ok("attach", "1", "--file", os.path.join(p.cwd, "exact"))
    q.refused(["attach", "1", "--file", os.path.join(p.cwd, "over")], "input-too-large")
    q.refused(["add", "--library", "lib", "--notebook", "book", "--file", os.path.join(p.cwd, "over")], "input-too-large")
    q.refused(["add", "--library", "lib", "--notebook", "book", "--stdin"], "input-too-large", stdin=b"x" * (BODY_LIMIT + 1))
    check(q.listed() == [1], "nothing added by refused input")


def refusals():
    p = Profile("refusals")
    p.add("# A\nb")
    write(os.path.join(p.cwd, "ok.md"), b"# ok")
    os.symlink("ok.md", os.path.join(p.cwd, "link.md"))
    before = tree(p.store)
    scope = ["add", "--library", "lib", "--notebook", "book"]
    p.refused([*scope, "--file", "link.md"], "input-unsafe")
    p.refused([*scope, "--file", p.cwd])
    p.refused([*scope, "--file", "absent.md"])
    p.refused([*scope, "--stdin"], "input-not-text", stdin=b"\xff\xfe")
    usage = [
        scope, [*scope, "--stdin", "--file", "ok.md"], [*scope, "--stdin", "--stdin"],
        ["add", "--library=lib", "--notebook", "book", "--stdin"], [*scope, "--stdin", "--tag", "nocolon"],
        [*scope, "--stdin", "--tag", "person:"], [*scope, "--stdin", "--topic", "chat-log"],
        ["show"], ["show", "1", "2"], ["show", "--", "1"], ["show", "-o", "json", "1"], ["show", "1", "--output", "yaml"],
        ["show", "1", "--output", "json", "--output", "json"], ["list", "--category", "notes"], ["list", "--limit", "1"],
        ["search"], ["search", "a", "--limit", "-1"], ["search", "a", "--limit", "18446744073709551616"],
        ["search", "a", "--class", "a", "--class", "b"], ["link", "1"], ["attach", "1"],
        ["update", "1", "--stdin"], ["update", "1", "--expected-revision", "1"],
        ["update", "1", "--expected-revision", "18446744073709551616", "--stdin"],
        ["update", "1", "--expected-revision", "x", "--stdin"],
    ]
    for args in usage:
        p.refused(args, code=2, stdin=b"# never")
    check(tree(p.store) == before, "refused commands change nothing")

    explicit = Profile("explicit")
    other = mkdir(os.path.join(explicit.cwd, "store"))
    done = explicit.know("list", "--store", other, "--library", "lib", "--notebook", "book", "--topicless")
    check(done.returncode == 0, f"explicit list {done.stderr[:200]!r}")
    check(not os.path.exists(os.path.join(explicit.home, ".noko")), "explicit forms never touch the profile")
    done = p.know("list", "--store", other, "--library", "lib", "--notebook", "book", "--topicless")
    check(done.returncode == 0 and b"A" not in done.stdout, "explicit store is isolated from the profile")
    done = p.know("attach", "1", "--store", other, "--library", "lib", "--notebook", "book", "--topicless", "--file", "ok.md")
    check(done.returncode == 2, "explicit attach still requires a media type")

    p.refused(["list"], "no-home", env={"PATH": "/usr/bin:/bin"})
    old = Profile("incompatible")
    parent = old.home
    for part in ROOT_PARTS:
        parent = mkdir(os.path.join(parent, part))
    write(os.path.join(old.root, "knowledge.sqlite"), b"synthetic earlier database")
    kept = tree(old.root)
    old.refused(["list"], "incompatible-store")
    old.refused(["add", "--library", "lib", "--notebook", "book", "--stdin"], "incompatible-store", stdin=b"# x")
    check(tree(old.root) == kept, "earlier data untouched")

    linked = Profile("linked")
    parent = linked.home
    for part in ROOT_PARTS[:-1]:
        parent = mkdir(os.path.join(parent, part))
    target = mkdir(os.path.join(linked.cwd, "elsewhere"))
    os.symlink(target, linked.root)
    linked.refused(["list"], "unsafe-store")
    check(os.listdir(target) == [], "linked root untouched")


def main():
    shapes()
    publication()
    limits()
    refusals()
    print("knowledge operation CLI checks ok", COUNT[0])


main()
