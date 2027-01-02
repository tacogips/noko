"""Real `noko knowledge` subprocesses against a built executable.

Usage: cli_check.py NOKO_BINARY SCRATCH_DIR SOURCE_REPLAY_BINARY

SCRATCH_DIR is a private (0700) directory with every link resolved, supplied by
the gate (a pinned Raven run directory). Every store, input and output lives in
a fresh child of it. Fixtures are synthetic. stdin of each child is either a
deliberate pipe carrying a payload or a held-open pipe nobody writes to, so a
refused command that reads stdin would hang and fail; read-only commands also
run with stdin closed. Nothing here deletes anything: the owner of the run
reclaims the scratch directory.
"""
import hashlib
import json
import os
import pty
import signal
import subprocess
import sys
import threading

BIN = os.path.abspath(sys.argv[1])
ROOT = os.path.realpath(sys.argv[2])
SOURCE_REPLAY = os.path.abspath(sys.argv[3])
FAILS = []
COUNT = [0]
CANARY = "CANARY-secret-4d2e91"
MIB = 1024 * 1024


def check(cond, what):
    COUNT[0] += 1
    if not cond:
        FAILS.append(what)
        print("FAIL:", what, file=sys.stderr)


_serial = [0]


def fresh(name):
    _serial[0] += 1
    path = os.path.join(ROOT, f"{name}.{_serial[0]}")
    os.mkdir(path, 0o700)
    os.chmod(path, 0o700)
    return path


def scope(store, topic=None):
    return ["--store", store, "--library", "lib", "--notebook", "book",
            *(["--topic", topic] if topic is not None else ["--topicless"])]


def run(args, stdin=None, timeout=60, stdout=subprocess.PIPE, close_stdin=False, env_extra=None):
    """Run noko knowledge. stdin=None holds an unwritten pipe; bytes feed it."""
    env = {"PATH": "/usr/bin:/bin", "HOME": ROOT, "NOKO_CANARY": CANARY}
    if env_extra:
        env.update(env_extra)
    if close_stdin:
        return subprocess.run([BIN, "knowledge", *args], stdin=subprocess.DEVNULL, stdout=stdout,
                              stderr=subprocess.PIPE, env=env, timeout=timeout,
                              preexec_fn=lambda: os.close(0))
    if stdin is not None:
        return subprocess.run([BIN, "knowledge", *args], input=stdin, stdout=stdout,
                              stderr=subprocess.PIPE, env=env, timeout=timeout)
    held_read, held_write = os.pipe()
    try:
        return subprocess.run([BIN, "knowledge", *args], stdin=held_read, stdout=stdout,
                              stderr=subprocess.PIPE, env=env, timeout=timeout)
    except subprocess.TimeoutExpired:
        check(False, f"{args[:1]} waited on stdin")
        return subprocess.CompletedProcess(args, -9, b"", b"")
    finally:
        os.close(held_read)
        os.close(held_write)


def consent(op, ident, version, revision, /, topic=None, peer=None, **override):
    # op/ident/version/revision are positional-only so the keyword overrides
    # verb/id/lib/book/version/revision alter only the confirmation token.
    fields = dict(verb=op, id=str(ident), lib="lib", book="book", version=str(version), revision=str(revision))
    fields.update(override)
    where = ["topicless"] if topic is None else ["topic", topic]
    token = ["--confirm", fields["verb"], "user", fields["id"], fields["lib"], fields["book"], *where,
             fields["version"], fields["revision"]]
    if peer is not None:
        token += ["PEER", str(peer)]
    return ["--actor", "user", "--version", str(version), "--revision", str(revision), *token]


def tree(path):
    out = {}
    for base, dirs, files in os.walk(path):
        for name in sorted(dirs + files):
            full = os.path.join(base, name)
            st = os.lstat(full)
            digest = ""
            if os.path.isfile(full) and not os.path.islink(full):
                with open(full, "rb") as fh:
                    digest = hashlib.sha256(fh.read()).hexdigest()
            out[os.path.relpath(full, path)] = (st.st_mode, st.st_size, digest)
    return out


def loser_reason(stderr):
    """Classify a refused writer's stderr into an allowlisted category; never echoes the text."""
    for needle, reason in ((b"unsafe", "unsafe-store"), (b"stale", "stale"), (b"busy", "busy")):
        if needle in stderr:
            return reason
    return "other"


def js(proc):
    try:
        return json.loads(proc.stdout)
    except ValueError:
        check(False, f"not JSON: {proc.stdout[:120]!r}")
        return {}


def write_file(path, data):
    with open(path, "wb") as fh:
        fh.write(data)
    os.chmod(path, 0o600)
    return path


def create(store, ident, version, text, topic=None, extra=(), stdin_text=True):
    return run(["create", str(ident), *scope(store, topic), *consent("create", ident, version, 0, topic),
                "--stdin", *extra, "--output", "json"], stdin=text if isinstance(text, bytes) else text.encode())


def named_sources():
    store = fresh("sources")
    marker = b"private body for named-source fixture"
    title = "東京検索"
    for version, (ident, topic, lib, book) in enumerate(
        [(7, None, "lib", "book"), (8, "east", "lib", "book"),
         (1, "east", "other", "book"), (2, None, "lib", "other")]
    ):
        selectors = scope(store, topic)
        selectors[3], selectors[5] = lib, book
        token = consent("create", ident, version, 0, topic, lib=lib, book=book)
        proc = run(["create", str(ident), *selectors, *token, "--stdin"],
                   stdin=f"# {title}\n".encode() + marker)
        check(proc.returncode == 0, f"named source seed {ident}: {proc.stderr!r}")

    objects = os.path.join(store, "objects")
    os.mkdir(objects, 0o700)
    index = write_file(os.path.join(store, "search-index.sqlite"), b"index sentinel")
    img = os.path.join(store, "knowledge.img")
    with open(img, "rb") as source:
        frozen = source.read()
    object_tree = tree(objects)

    def call(args, status=0, reason=b""):
        proc = run(args, close_stdin=True)
        check(proc.returncode == status, f"source call {args[:3]} exit {proc.returncode}: {proc.stderr!r}")
        check((proc.stderr == b"" if status == 0 else proc.stdout == b"" and reason in proc.stderr)
              and marker not in proc.stdout + proc.stderr, f"source disclosure {args[:3]}")
        with open(img, "rb") as source:
            check(source.read() == frozen, "source call preserved note bytes")
        with open(index, "rb") as sentinel:
            check(sentinel.read() == b"index sentinel" and tree(objects) == object_tree,
                  "source call preserved index sentinel and objects")
        return proc

    def owner(action, name=None, gen=None, topic=None, notebook="book", status=0, reason=b""):
        args = ["source", action, *([name] if name else []), "--store", store, "--output", "json"]
        if gen is not None:
            args += ["--generation", str(gen)]
        if action in ("create", "rotate", "revoke"):
            where = []
            if action != "revoke":
                where = ["topicless"] if topic is None else ["topic", topic]
                args += ["--library", "lib", "--notebook", notebook, "--" + where[0], *where[1:]]
                where = ["lib", notebook, *where]
            args += ["--actor", "user", "--confirm", action, "user", name, str(gen), *where]
        result = call(args, status, reason)
        return js(result) if not status else {}

    def named(name, gen):
        return ["--store", store, "--source", name, "--generation", str(gen)]

    def equal_reads(name, gen, topic, ident):
        for mode in ("text", "json"):
            for verb in ("list", "find"):
                tail = ["--title", title] if verb == "find" else ["--limit", "1", "--category", "knowledge"]
                tail += ["--output", mode]
                literal = call([verb, *scope(store, topic), *tail])
                selected = call([verb, *named(name, gen), *tail])
                check(literal.stdout == selected.stdout, f"named {verb} equals literal in {mode}")
                if mode == "json":
                    doc = js(selected)
                    ids = [row["id"] for row in doc["notes"]] if verb == "list" else [doc["id"]]
                    check(ids == [str(ident)] and "next" not in doc, f"exact {verb} IDs for {name}")
                else:
                    key = b"id=" if verb == "list" else b"id: "
                    ids = [line.split(key, 1)[1].split()[0]
                           for line in selected.stdout.splitlines() if key in line]
                    check(ids == [str(ident).encode()], f"exact text {verb} IDs for {name}")

    for name, topic in (("alpha", None), ("beta", "east")):
        check(owner("create", name, 0, topic).get("generation") == "1", "source create receipt")
    check(owner("list").get("sources") ==
          [{"name": name, "generation": "1", "state": "live"} for name in ("alpha", "beta")], "sorted sources")
    for name, topic, ident in (("alpha", None, 7), ("beta", "east", 8)):
        doc = owner("inspect", name)
        presence = doc.get("topicless") is True if topic is None else doc.get("topic") == topic
        check(presence and doc.get("library") == "lib" and doc.get("notebook") == "book", f"inspect {name}")
        check(owner("test", name, 1) == {"ok": True, "verb": "source test", "name": name, "generation": "1"},
              f"real source test {name}")
        equal_reads(name, 1, topic, ident)
        check(js(call(["list", *named(name, 1), "--after", str(ident), "--output", "json"]))["notes"] == [],
              "named pagination stops at the scope boundary")
        call(["find", *named(name, 1), "--title", "absent-title"], 1, b"not-found")

    check(owner("rotate", "alpha", 1, "east").get("generation") == "2", "source rotate receipt")
    call(["list", *named("alpha", 1)], 1, b"source-stale")
    equal_reads("alpha", 2, "east", 8)
    equal_reads("beta", 1, "east", 8)
    check(owner("revoke", "alpha", 2).get("generation") == "3", "source revoke receipt")
    check(owner("inspect", "alpha") == {"ok": True, "verb": "source inspect", "name": "alpha",
                                       "generation": "3", "state": "revoked"}, "durable tombstone without scope")
    for generation in (1, 2):
        call(["list", *named("alpha", generation)], 1, b"source-revoked")
    owner("create", "alpha", 0, status=1, reason=b"source-revoked")
    equal_reads("beta", 1, "east", 8)
    for topic, ident in ((None, 7), ("east", 8)):
        check(js(call(["find", *scope(store, topic), "--title", title, "--output", "json"]))["id"] == str(ident),
              "literal scope survives revocation")

    owner("create", "empty", 0, notebook="empty")
    owner("test", "empty", 1)
    check(js(call(["list", *named("empty", 1), "--output", "json"]))["notes"] == [], "empty source valid")
    ordinary = fresh("ordinary-home")
    check(run(["list", "--output", "json"], close_stdin=True,
              env_extra={"HOME": ordinary}).returncode == 0, "ordinary list still works")
    for args, reason in (
        (["list", "--source", "beta", "--generation", "1"], b"usage-missing-option"),
        (["list", "--store", store, "--source", "beta"], b"usage-missing-option"),
        (["list", *named("beta", 1), "--topic", "east"], b"usage-conflicting-option"),
    ):
        call(args, 2, reason)


def source_process_crashes_and_acl():
    store = fresh("source-crash-store")
    check(create(store, 7, 0, b"# crash fixture\n").returncode == 0, "source crash seed")
    catalogue = os.path.join(store, "knowledge.sources")
    stage = catalogue + ".stage"
    image = os.path.join(store, "knowledge.img")

    def data(path):
        with open(path, "rb") as stream:
            return stream.read()

    def owner(action, name, gen, topic=None):
        where = ["topicless"] if topic is None else ["topic", topic]
        return ["source", action, name, *scope(store, topic), "--generation", gen, "--actor", "user",
                "--confirm", action, "user", name, gen, "lib", "book", *where, "--output", "json"]

    def inspect(name):
        proc = run(["source", "inspect", name, "--store", store, "--output", "json"], close_stdin=True)
        check(proc.returncode == 0 and proc.stderr == b"", f"reopened source {name}")
        return js(proc)

    notes = data(image)
    for name in ("alpha", "beta"):
        check(run(owner("create", name, "0"), close_stdin=True).returncode == 0, f"crash source {name}")
    old = data(catalogue)
    beta = inspect("beta")
    rotate = owner("rotate", "alpha", "1", "east")
    child_env = {"PATH": "/usr/bin:/bin", "HOME": ROOT}
    for point in ("before-rename", "after-rename"):
        proc = subprocess.run([SOURCE_REPLAY, "--crash-source", point, *rotate], stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=30, env=child_env)
        check(proc.returncode == 83 and not (proc.stdout or proc.stderr), f"process terminated at {point}")
        alpha = inspect("alpha")
        if point == "before-rename":
            check(data(catalogue) == old and os.path.isfile(stage) and alpha.get("generation") == "1"
                  and alpha.get("topicless") is True, "reopen kept old bytes and ignored abandoned stage")
        else:
            check(data(catalogue) != old and not os.path.exists(stage) and alpha.get("generation") == "2"
                  and alpha.get("topic") == "east", "reopen found the whole replacement without a receipt")
        check(inspect("beta") == beta and data(image) == notes, f"unchanged unrelated source and notes at {point}")
    installed = data(catalogue)
    proc = run(rotate, close_stdin=True)
    check(proc.returncode == 1 and not proc.stdout and b"source-stale" in proc.stderr
          and data(catalogue) == installed, "repeating a lost rotation cannot advance twice")

    read_end, write_end = os.pipe()
    os.close(read_end)
    try:
        proc = run(owner("rotate", "alpha", "2"), close_stdin=True, stdout=write_end)
    finally:
        os.close(write_end)
    check(proc.returncode == 1 and b"output-failed" in proc.stderr and b"source inspect" in proc.stderr,
          "broken receipt stream reports reconciliation")
    alpha = inspect("alpha")
    check(alpha.get("generation") == "3" and alpha.get("topicless") is True
          and inspect("beta") == beta and data(image) == notes, "lost receipt still advances exactly once")
    installed = data(catalogue)

    for path in (catalogue, store):
        proc = subprocess.run(["/bin/chmod", "+a", "everyone deny delete", path],
                              capture_output=True, timeout=15, env=child_env)
        check(proc.returncode == 0, f"set extended ACL on {os.path.basename(path)}: {proc.stderr!r}")
        listing = run(["source", "list", "--store", store], close_stdin=True)
        check(listing.returncode == 1 and not listing.stdout and b"source-unsafe" in listing.stderr,
              f"refused extended ACL on {os.path.basename(path)}")
        proc = subprocess.run(["/bin/chmod", "-N", path], capture_output=True, timeout=15, env=child_env)
        check(proc.returncode == 0 and data(image) == notes and data(catalogue) == installed,
              "ACL refusal preserved committed bytes")


def main():
    # ---- help and routing ---------------------------------------------------
    help_a = run(["--help"])
    check(help_a.returncode == 0 and help_a.stderr == b"" and help_a.stdout.startswith(b"noko knowledge:"), "help exit")
    check(run(["-h"]).stdout == help_a.stdout, "-h equals --help")
    for verb in ("create", "show", "export", "list", "find", "edit", "attach", "read-attachment", "link", "related", "delete"):
        check(f"noko knowledge {verb} ".encode() in help_a.stdout, f"help lists {verb}")
    for args in ([], ["--help", "x"], ["-h", "-h"], ["list", "--help"], ["bogus"], ["list", "-h"]):
        proc = run(args)
        check(proc.returncode == 2 and proc.stdout == b"", f"{args}: usage exit {proc.returncode}")
    # Existing commands keep their meaning: version still answers one line.
    version = subprocess.run([BIN, "--version"], capture_output=True, stdin=subprocess.DEVNULL, timeout=20)
    check(version.returncode == 0 and version.stdout.startswith(b"noko "), "--version unchanged")

    named_sources()
    source_process_crashes_and_acl()

    # ---- empty store, create, read --------------------------------------------
    store = fresh("store")
    snap = tree(store)
    for out_mode in ("text", "json"):
        proc = run(["list", *scope(store), "--output", out_mode], close_stdin=True)
        check(proc.returncode == 0 and proc.stderr == b"", f"empty list {out_mode}")
        if out_mode == "json":
            doc = js(proc)
            check(doc.get("ok") is True and doc.get("version") == "0" and doc.get("notes") == [], "empty list JSON")
    check(tree(store) == snap, "reads created files")

    body = "# 東京メモ\n日本語の本文 😀\n\nline three sk-ABCDEFGH123456 tail\n".encode()
    proc = create(store, 7, 0, body, extra=["--tag", "person:Ada", "--tag", "x-y:z"])
    check(proc.returncode == 0, f"create: {proc.stderr!r}")
    doc = js(proc)
    check(doc.get("version") == "1" and doc.get("id") == "7" and doc.get("revision") == "1" and doc.get("changed") is True,
          "create receipt")
    shown = js(run(["show", "7", *scope(store), "--output", "json"], close_stdin=True))
    check(shown.get("title") == "東京メモ" and shown.get("revision") == "1" and shown.get("topicless") is True, "show JSON")
    check([r["class"] for r in shown.get("items", []) if r["kind"] == "tag"] == ["person", "x-y"], "show tags")
    check(b"ABCDEFGH" not in run(["show", "7", *scope(store)]).stdout, "show never prints the body")
    exp = run(["export", "7", *scope(store), "--revision", "1", "--raw-stdout"], close_stdin=True)
    check(exp.returncode == 0 and exp.stdout == body.replace(b"sk-ABCDEFGH123456", b"[REDACTED]") and exp.stderr == b"",
          "export is the redacted body, byte for byte")
    check(js(run(["find", *scope(store), "--title", "東京メモ", "--output", "json"], close_stdin=True)).get("id") == "7", "find")

    # ---- edit keeps tags, replaces, clears ------------------------------------
    proc = run(["edit", "7", *scope(store), *consent("edit", 7, 1, 1), "--stdin", "--output", "json"], stdin="# 東京メモ v2\n".encode("utf-8"))
    check(proc.returncode == 0 and js(proc).get("revision") == "2", "edit")
    kinds = [r["class"] for r in js(run(["show", "7", *scope(store), "--output", "json"], close_stdin=True)).get("items", []) if r["kind"] == "tag"]
    check(kinds == ["person", "x-y"], "edit kept the tags")
    proc = run(["edit", "7", *scope(store), *consent("edit", 7, 2, 2), "--stdin", "--tag", "event:Trip", "--output", "json"], stdin=b"# v3\n")
    kinds = [r["class"] for r in js(run(["show", "7", *scope(store), "--output", "json"], close_stdin=True)).get("items", []) if r["kind"] == "tag"]
    check(proc.returncode == 0 and kinds == ["event"], "edit replaced the tags")
    proc = run(["edit", "7", *scope(store), *consent("edit", 7, 3, 3), "--stdin", "--clear-tags", "--output", "json"], stdin=b"# v4\n")
    kinds = [r for r in js(run(["show", "7", *scope(store), "--output", "json"], close_stdin=True)).get("items", []) if r["kind"] == "tag"]
    check(proc.returncode == 0 and kinds == [], "edit cleared the tags")

    # ---- attachments: binary round trip and deduplication -----------------------
    blob = bytes(range(256)) * 3 + b"\r\n\x00end"
    digest = hashlib.sha256(blob).hexdigest()
    att = run(["attach", "7", *scope(store), *consent("attach", 7, 4, 4), "--media-type", "application/octet-stream",
               "--stdin", "--output", "json"], stdin=blob)
    check(att.returncode == 0 and js(att).get("digest") == digest and js(att).get("length") == str(len(blob)), "attach")
    again = run(["attach", "7", *scope(store), *consent("attach", 7, 5, 5), "--media-type", "application/octet-stream",
                 "--stdin", "--output", "json"], stdin=blob)
    check(again.returncode == 0 and js(again).get("changed") is False and js(again).get("version") == "5", "duplicate attach changes nothing")
    back = run(["read-attachment", "7", *scope(store), "--revision", "5", "--digest", digest, "--raw-stdout"], close_stdin=True)
    check(back.returncode == 0 and back.stdout == blob, "attachment bytes round trip")
    check(run(["read-attachment", "7", *scope(store), "--revision", "5", "--digest", "0" * 64, "--raw-stdout"], close_stdin=True).returncode == 1,
          "unknown digest")
    check(run(["read-attachment", "7", *scope(store), "--revision", "4", "--digest", digest, "--raw-stdout"], close_stdin=True).returncode == 1,
          "digest alone never suffices: stale revision")

    # ---- link, related, hidden peers, delete ------------------------------------
    other = fresh("store")
    check(create(other, 1, 0, b"# a\n").returncode == 0 and create(other, 2, 1, b"# b\n").returncode == 0, "seed two notes")
    link = run(["link", "1", "2", *scope(other), "--peer-revision", "1", *consent("link", 1, 2, 1, peer=2), "--output", "json"])
    check(link.returncode == 0 and js(link).get("revision") == "2", "link")
    rel = js(run(["related", "1", *scope(other), "--output", "json"], close_stdin=True))
    check([e["dst"] for e in rel.get("edges", [])] == ["2"] and rel["edges"][0]["kind"] == "link", "related")
    dup = run(["link", "1", "2", *scope(other), "--peer-revision", "1", *consent("link", 1, 3, 2, peer=2), "--output", "json"])
    check(dup.returncode == 0 and js(dup).get("changed") is False and js(dup).get("version") == "3", "duplicate link unchanged")
    # Peer in another scope: identical to a missing peer, nothing published.
    topic_store = fresh("store")
    check(create(topic_store, 1, 0, b"# in topic\n", topic="東京").returncode == 0, "topic fixture")
    check(create(topic_store, 2, 1, b"# topicless\n").returncode == 0, "topicless fixture")
    before = tree(topic_store)
    hidden = run(["link", "2", "1", *scope(topic_store), "--peer-revision", "1", *consent("link", 2, 2, 1, peer=1)])
    missing = run(["link", "2", "9", *scope(topic_store), "--peer-revision", "1", *consent("link", 2, 2, 1, peer=9)])
    check(hidden.returncode == 1 and hidden.stderr == missing.stderr and b"not-found" in hidden.stderr, "hidden peer equals missing peer")
    check(tree(topic_store) == before, "hidden peer changed the store")
    for verb in ("show", "related"):
        a = run([verb, "1", *scope(topic_store)], close_stdin=True)
        b = run([verb, "99", *scope(topic_store)], close_stdin=True)
        check(a.returncode == 1 and (a.stdout, a.stderr) == (b.stdout, b.stderr), f"{verb}: cross-scope looks absent")
    check(run(["show", "1", *scope(topic_store, "東京")], close_stdin=True).returncode == 0, "topic scope sees its own note")
    check(run(["list", *scope(topic_store, "東京")], close_stdin=True).stdout.count(b"id=") == 1, "topic list")
    proc = run(["delete", "1", *scope(other), *consent("delete", 1, 3, 2)])
    check(proc.returncode == 0, "delete")
    check(run(["show", "1", *scope(other)], close_stdin=True).returncode == 1, "deleted note is absent")
    check(b"id-unavailable" in create(other, 1, 4, b"# again\n").stderr, "retired ID is never reused")
    check(run(["related", "2", *scope(other), "--output", "json"], close_stdin=True).returncode == 0, "peer survives")

    # ---- title search with colliding slugs ------------------------------------------
    find_store = fresh("store")
    for i, (ident, title) in enumerate(((5, "Weekly Plan"), (3, "weekly   plan!"), (9, "別のメモ"))):
        check(create(find_store, ident, i, f"# {title}\n").returncode == 0, f"find fixture {ident}")
    check(js(run(["find", *scope(find_store), "--title", "WEEKLY PLAN", "--output", "json"], close_stdin=True)).get("id") == "3",
          "lowest ID wins a slug collision")
    check(run(["find", *scope(find_store), "--title", "none such"], close_stdin=True).returncode == 1, "title miss")

    # ---- paging ------------------------------------------------------------------------
    page_store = fresh("store")
    for n in range(1, 6):
        topic = "東京" if n % 2 == 0 else None
        check(create(page_store, n, n - 1, f"# note {n}\n", topic=topic).returncode == 0, f"page fixture {n}")
    first = js(run(["list", *scope(page_store), "--limit", "2", "--output", "json"], close_stdin=True))
    check([r["id"] for r in first["notes"]] == ["1", "3"] and first.get("next") == "3", "topicless page 1")
    second = js(run(["list", *scope(page_store), "--limit", "2", "--after", "3", "--output", "json"], close_stdin=True))
    check([r["id"] for r in second["notes"]] == ["5"] and "next" not in second, "topicless page 2")

    # ---- consent, stale and malformed input, store byte-identical -----------------------
    guard = fresh("store")
    check(create(guard, 7, 0, b"# one\n").returncode == 0, "guard fixture")
    frozen = tree(guard)
    payload = b"# changed\n"
    mismatches = [
        consent("edit", 7, 1, 1, verb="delete"), consent("edit", 7, 1, 1, id="6"), consent("edit", 7, 1, 1, lib="other"),
        consent("edit", 7, 1, 1, book="other"), consent("edit", 7, 1, 1, topic="x"), consent("edit", 7, 1, 1, version="2"),
        consent("edit", 7, 1, 1, revision="2"), consent("edit", 7, 1, 1, peer=8),
    ]
    for i, tail in enumerate(mismatches):
        proc = run(["edit", "7", *scope(guard), *tail, "--stdin"])  # held-open stdin: a read would hang
        check(proc.returncode == 2 and proc.stdout == b"" and b"consent-mismatch" in proc.stderr, f"consent mismatch {i}: {proc.returncode}")
        check(tree(guard) == frozen, f"consent mismatch {i} changed the store")
    for what, args, want in (
        ("stale version", consent("edit", 7, 2, 1), b"stale-version"),
        ("stale revision", consent("edit", 7, 1, 2), b"stale-revision"),
        ("missing note", consent("edit", 9, 1, 1), b"not-found"),
    ):
        ident = "9" if want == b"not-found" else "7"
        proc = run(["edit", ident, *scope(guard), *args, "--stdin"])
        check(proc.returncode == 1 and want in proc.stderr and proc.stdout == b"", f"{what}: {proc.returncode} {proc.stderr!r}")
        check(tree(guard) == frozen, f"{what} changed the store")
    for what, data in (("invalid UTF-8", b"bad \xff"), ("NUL", b"a\x00b"), ("overlong", b"\xc0\xaf")):
        proc = run(["edit", "7", *scope(guard), *consent("edit", 7, 1, 1), "--stdin"], stdin=data)
        check(proc.returncode == 1 and b"input-not-text" in proc.stderr and tree(guard) == frozen, what)
    # Peer revision is checked against the peer, never trusted.
    check(create(guard, 8, 1, b"# peer\n").returncode == 0, "peer fixture")
    frozen = tree(guard)
    proc = run(["link", "7", "8", *scope(guard), "--peer-revision", "3", *consent("link", 7, 2, 1, peer=8)])
    check(proc.returncode == 1 and b"stale-revision" in proc.stderr and tree(guard) == frozen, "stale peer revision")

    malformed = [
        ["show"], ["show", "07", *scope(guard)], ["show", "0", *scope(guard)], ["show", "-1", *scope(guard)],
        ["show", "18446744073709551616", *scope(guard)], ["show", "7", "8", *scope(guard)],
        ["show", "7", *scope(guard), "--store", guard], ["show", "7", *scope(guard), "--topic", "x"],
        ["show", "7", *scope(guard), "--stdin"], ["show", "7", *scope(guard), "--bogus"],
        ["show", "7", "--store", "relative", "--library", "l", "--notebook", "b", "--topicless"],
        ["show", "7", "--store", guard, "--library", "l", "--notebook", "b"],
        ["list", *scope(guard), "--limit", "0"], ["list", *scope(guard), "--limit", "101"],
        ["list", *scope(guard), "--after", "0"], ["list", *scope(guard), "--output", "yaml"],
        ["export", "7", *scope(guard), "--revision", "1"], ["export", "7", *scope(guard), "--revision", "0", "--raw-stdout"],
        ["read-attachment", "7", *scope(guard), "--revision", "1", "--digest", "AB", "--raw-stdout"],
        ["create", "7", *scope(guard), *consent("create", 7, 2, 0)],
        ["create", "7", *scope(guard), *consent("create", 7, 2, 0), "--stdin", "--file", "/x"],
        ["create", "7", *scope(guard), *consent("create", 7, 2, 0), "--stdin", "--tag", "person:A", "--tag", "person:A"],
        ["create", "7", *scope(guard), *consent("create", 7, 2, 0), "--stdin", "--tag", "category:chat log"],
        ["edit", "7", *scope(guard), *consent("edit", 7, 2, 1), "--stdin", "--clear-tags", "--tag", "person:A"],
        ["edit", "7", *scope(guard), "--actor", "ai", "--version", "2", "--revision", "1", "--stdin"],
        ["attach", "7", *scope(guard), *consent("attach", 7, 2, 1), "--stdin"],
        ["link", "7", "7", *scope(guard), "--peer-revision", "1", *consent("link", 7, 2, 1, peer=7)],
        ["delete", "7", *scope(guard), "--actor", "user", "--version", "2", "--revision", "1"],
        ["show", "7", *scope(guard), b"\xff"],
        ["show", "7", *scope(guard), "a" * 5000],
    ]
    for args in malformed:
        try:
            proc = run(args, close_stdin=True)
        except ValueError:
            continue
        check(proc.returncode == 2 and proc.stdout == b"", f"{args[:3]}: malformed exit {proc.returncode}")
        for secret in (CANARY.encode(), guard.encode()):
            check(secret not in proc.stderr, f"{args[:2]}: diagnostics echoed an input")
    check(tree(guard) == frozen, "malformed commands changed the store")

    # ---- transfers: limits, links, FIFOs, short reads -----------------------------------
    big = fresh("store")
    note = write_file(os.path.join(ROOT, f"exact.{_serial[0]}.md"), b"a" * (16 * MIB))
    proc = run(["create", "1", *scope(big), *consent("create", 1, 0, 0), "--file", note, "--output", "json"])
    check(proc.returncode == 0, f"16 MiB file: {proc.stderr!r}")
    over = write_file(os.path.join(ROOT, f"over.{_serial[0]}.md"), b"a" * (16 * MIB + 1))
    frozen = tree(big)
    proc = run(["create", "2", *scope(big), *consent("create", 2, 1, 0), "--file", over])
    check(proc.returncode == 1 and b"input-too-large" in proc.stderr and tree(big) == frozen, "one over via file")
    child = subprocess.Popen([BIN, "knowledge", "create", "2", *scope(big), *consent("create", 2, 1, 0), "--stdin"],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        child.stdin.write(b"a" * (16 * MIB + 1))
        child.stdin.close()
    except (BrokenPipeError, OSError):
        pass
    err = child.stderr.read()
    child.wait(timeout=60)
    check(child.returncode == 1 and b"input-too-large" in err and tree(big) == frozen, "one over via stdin")
    blob = os.urandom(32 * MIB)
    proc = run(["attach", "1", *scope(big), *consent("attach", 1, 1, 1), "--media-type", "application/octet-stream", "--stdin", "--output", "json"],
               stdin=blob, timeout=120)
    check(proc.returncode == 0 and js(proc).get("length") == str(32 * MIB), f"32 MiB attachment: {proc.stderr!r}")
    after_att = tree(big)
    child = subprocess.Popen([BIN, "knowledge", "attach", "1", *scope(big), *consent("attach", 1, 2, 2),
                              "--media-type", "application/octet-stream", "--stdin"],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        child.stdin.write(blob + b"x")
        child.stdin.close()
    except (BrokenPipeError, OSError):
        pass
    err = child.stderr.read()
    child.wait(timeout=60)
    check(child.returncode == 1 and b"input-too-large" in err and tree(big) == after_att, "attachment one over")

    inputs = fresh("inputs")
    good = write_file(os.path.join(inputs, "note.md"), "# file note\n".encode())
    link_dir = os.path.join(ROOT, f"linked.{_serial[0]}")
    os.symlink(inputs, link_dir)
    hard = os.path.join(inputs, "hard.md")
    os.link(good, hard)
    soft = os.path.join(inputs, "soft.md")
    os.symlink(good, soft)
    fifo = os.path.join(inputs, "fifo")
    os.mkfifo(fifo, 0o600)
    xstore = fresh("store")
    frozen = tree(xstore)
    for bad_input in (os.path.join(link_dir, "note.md"), hard, soft, fifo, inputs, os.path.join(inputs, "..", "inputs", "note.md"), "relative.md"):
        proc = run(["create", "1", *scope(xstore), *consent("create", 1, 0, 0), "--file", bad_input])
        check(proc.returncode in (1, 2) and proc.stdout == b"" and tree(xstore) == frozen, f"unsafe input {os.path.basename(bad_input)}: {proc.returncode}")
    single = write_file(os.path.join(inputs, "single.md"), "# single link\n".encode())
    proc = run(["create", "1", *scope(xstore), *consent("create", 1, 0, 0), "--file", single, "--output", "json"])
    check(proc.returncode == 0, "regular single-link file input")
    # A store reached through a link, or loosely permissioned, is refused.
    linked_store = os.path.join(ROOT, f"slink.{_serial[0]}")
    os.symlink(xstore, linked_store)
    check(run(["list", *scope(linked_store)], close_stdin=True).returncode == 1, "symlinked store")
    check(run(["list", "--store", os.path.join(link_dir, ".."), "--library", "l", "--notebook", "b", "--topicless"], close_stdin=True).returncode in (1, 2),
          "dot-dot store")
    loose = fresh("store")
    os.chmod(loose, 0o755)
    check(b"unsafe-store" in run(["list", *scope(loose)], close_stdin=True).stderr, "loose store directory")
    # Short reads: a payload delivered in slow pieces is read in full.
    slow = fresh("store")
    child = subprocess.Popen([BIN, "knowledge", "create", "1", *scope(slow), *consent("create", 1, 0, 0), "--stdin", "--output", "json"],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    for piece in (b"# slow ", b"note\n", b"tail"):
        child.stdin.write(piece)
        child.stdin.flush()
        threading.Event().wait(0.05)
    child.stdin.close()
    out, err = child.communicate(timeout=30)
    check(child.returncode == 0, f"slow stdin: {err!r}")
    check(run(["export", "1", *scope(slow), "--revision", "1", "--raw-stdout"], close_stdin=True).stdout == b"# slow note\ntail", "slow stdin content")

    # ---- missing file, empty stdin, CRLF/multiline round trip ------------------------------------
    edge = fresh("store")
    frozen = tree(edge)
    gone = os.path.join(inputs, "does-not-exist.md")
    for verb_args in (["create", "1", *scope(edge), *consent("create", 1, 0, 0), "--file", gone],):
        proc = run(verb_args)
        check(proc.returncode in (1, 2) and proc.stdout == b"" and tree(edge) == frozen and CANARY.encode() not in proc.stderr,
              f"missing input file: {proc.returncode}")
    empty = run(["create", "1", *scope(edge), *consent("create", 1, 0, 0), "--stdin", "--output", "json"], stdin=b"")
    if empty.returncode == 0:
        check(run(["export", "1", *scope(edge), "--revision", "1", "--raw-stdout"], close_stdin=True).stdout == b"", "empty note round trip")
    else:
        check(empty.returncode == 1 and tree(edge) == frozen, f"empty stdin refused cleanly: {empty.returncode}")
    crlf = "# 改行\r\n二行目\r\n\r\n三行目 ✓\n末尾なし".encode()
    ident = 2 if empty.returncode == 0 else 1
    ver = 1 if empty.returncode == 0 else 0
    check(create(edge, ident, ver, crlf).returncode == 0, "crlf create")
    check(run(["export", str(ident), *scope(edge), "--revision", "1", "--raw-stdout"], close_stdin=True).stdout == crlf,
          "CRLF and missing trailing newline survive export byte for byte")

    # ---- output failures ---------------------------------------------------------------------
    read_end, write_end = os.pipe()
    os.close(read_end)
    broken = subprocess.run([BIN, "knowledge", "export", "7", *scope(store), "--revision", "5", "--raw-stdout"],
                            stdin=subprocess.DEVNULL, stdout=write_end, stderr=subprocess.PIPE, timeout=30)
    os.close(write_end)
    check(broken.returncode == 1 and broken.returncode >= 0, f"broken pipe: {broken.returncode}")
    closed = run(["list", *scope(store)], close_stdin=True, stdout=subprocess.DEVNULL)
    check(closed.returncode in (0, 1), "devnull output")
    master, slave = pty.openpty()
    try:
        tty = subprocess.run([BIN, "knowledge", "export", "7", *scope(store), "--revision", "5", "--raw-stdout"],
                             stdin=subprocess.DEVNULL, stdout=slave, stderr=subprocess.PIPE, timeout=30)
    finally:
        os.close(slave)
        os.close(master)
    check(tty.returncode == 2 and b"usage-raw-terminal" in tty.stderr, "raw bytes are refused on a terminal")

    # ---- terminal-safe display and redaction -----------------------------------------------------
    evil = fresh("store")
    title = "# esc\x1b[31m‮ title sk-ABCDEFGH98765\n"
    check(create(evil, 1, 0, title).returncode == 0, "control-character title")
    text = run(["show", "1", *scope(evil)], close_stdin=True).stdout
    check(b"\x1b" not in text and "‮".encode() not in text and b"ABCDEFGH98765" not in text and b"[REDACTED]" in text, "text display is safe")
    doc = js(run(["show", "1", *scope(evil), "--output", "json"], close_stdin=True))
    check(doc.get("ok") is True and "\x1b" not in json.dumps(doc, ensure_ascii=True).replace("\\u001b", ""), "json decodes")

    # ---- one race winner ------------------------------------------------------------------------------
    race = fresh("store")
    check(create(race, 1, 0, b"# race\n").returncode == 0, "race fixture")
    procs = []
    for n in range(4):
        procs.append(subprocess.Popen([BIN, "knowledge", "edit", "1", *scope(race), *consent("edit", 1, 1, 1), "--stdin", "--output", "json"],
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE))
    results = []
    for n, p in enumerate(procs):
        out, err = p.communicate(f"# writer {n}\n".encode(), timeout=60)
        results.append((p.returncode, err))
    winners = [r for r in results if r[0] == 0]
    check(len(winners) == 1, f"exactly one writer wins: {[r[0] for r in results]}")
    offending = [(r[0], loser_reason(r[1])) for r in results
                 if r[0] != 0 and not (r[0] == 1 and loser_reason(r[1]) in ("stale", "busy"))]
    check(not offending, f"losers refuse as stale or busy; offending (exit, reason): {offending}")
    check(js(run(["list", *scope(race), "--output", "json"], close_stdin=True)).get("version") == "2", "one version advance")

    # ---- no secrets in any diagnostic of a failed run ---------------------------------------------------
    proc = run(["show", "1", *scope(race), "--topic", CANARY], close_stdin=True)
    check(CANARY.encode() not in proc.stderr + proc.stdout, "argument values are never echoed")

    if FAILS:
        print(f"{len(FAILS)} of {COUNT[0]} knowledge CLI checks failed", file=sys.stderr)
        sys.exit(1)
    print(f"knowledge CLI checks ok ({COUNT[0]})")


if __name__ == "__main__":
    # Ignored (Python's default): a child that refuses early surfaces as BrokenPipeError.
    signal.signal(signal.SIGPIPE, signal.SIG_IGN)
    main()
