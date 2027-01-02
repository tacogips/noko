"""Exercise selected research close using the real research and knowledge CLIs."""
from contextlib import closing
import fcntl
import hashlib
import json
import os
import select
import sqlite3
import subprocess

LIBRARY, NOTEBOOK = "handover-library", "east-notebook"
REFUSED = "research handover authorization refused"
CONFLICT = "research handover conflicts with existing evidence"
UNCERTAIN = "research handover outcome is indeterminate"
BUSY = "research handover is busy"
MARKER = "sk-abcdefghijklmnop"


def scope(env, topic="topic:ops", notebook=NOTEBOOK, library=LIBRARY):
    place = ["--topicless"] if topic is None else ["--topic", topic]
    return ["--store", str(env.root / "knowledge"), "--library", library, "--notebook", notebook, *place]


def source_args(env, action, generation, *, name="east", topic="topic:ops", notebook=NOTEBOOK):
    place = ["topicless"] if topic is None else ["topic", topic]
    args = ["knowledge", "source", action, name, "--output", "json", "--generation", str(generation)]
    confirm = ["--actor", "user", "--confirm", action, "user", name, str(generation)]
    if action == "revoke":
        return args + ["--store", str(env.root / "knowledge")] + confirm
    return args + scope(env, topic, notebook) + confirm + [LIBRARY, notebook, *place]


def grant_fields(env, ref, *, topic="topic:ops", name="east", generation=1, notebook=NOTEBOOK):
    research, knowledge = ((env.root / sub).stat() for sub in ("store", "knowledge"))
    return ["handover-write-v1", str(os.geteuid()), str(research.st_dev & 0xffffffff), str(research.st_ino),
            str(knowledge.st_dev & 0xffffffff), str(knowledge.st_ino), "7", ref, topic, name,
            str(generation), LIBRARY, notebook]


def install(env, fields):
    directory = env.root / "knowledge"
    leaf = directory / "knowledge.handover-write"
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if fields is None:
            leaf.unlink(missing_ok=True)
        else:
            stage = directory / "grant.stage"
            with stage.open("xb") as out:
                out.write("\0".join(fields).encode())
                out.flush()
                os.fsync(out.fileno())
                fcntl.fcntl(out.fileno(), fcntl.F_FULLFSYNC)
            stage.replace(leaf)
        os.fsync(fd)
    finally:
        os.close(fd)


def selection(ref, name="east", generation=1):
    return ("research", "close", ref, "--sink", name, "--generation", str(generation))


def asked(env, topic="ops"):
    env.answer("回答 " + MARKER)
    return env.ask("research", "質問 " + MARKER, "--topic", topic)["thread_ref"]


def expected_markdown(ref):
    return (f"# Research conversation {ref}\n\nTopic: topic:ops\n"
            "\nUser: 質問 [REDACTED]\n\nBot: 回答 [REDACTED]\n")


def prepare(env, require):
    ref = asked(env)
    result = json.loads(env.ok(*source_args(env, "create", 0)).stdout)
    require(result["generation"] == "1", "real source creation")
    fields = grant_fields(env, ref)
    install(env, fields)
    return ref, fields


def logical(env, ref):
    key = f"handover-v1/7/{ref}".encode()
    rows = [r for r in env.receipts() if r[0] == key]
    return rows[0] if len(rows) == 1 else None


def image(env):
    return (env.root / "knowledge" / "knowledge.img").read_bytes()


def baseline(env):
    return (image(env), env.domain(), tuple(r for r in env.receipts() if r[4] == 2), env.launches())


def refuse(require, env, message, ref, args=None, variables=None):
    before = baseline(env)
    result = env.refused(message, *(args or selection(ref)), env=variables, cut="before_handover_ingest")
    require(result.stderr == f"noko: {message}\n", "handover refusal disclosed details")
    require(baseline(env) == before, "handover refusal mutated the domain or published a receipt")


def cut_at(require, env, point, ref):
    r = env.run(*selection(ref), cut=point)
    require((r.returncode, r.stdout, r.stderr) == (70, "", ""), f"handover cut missed {point}: {r}")


def witness(require, env, ref, note):
    row = logical(env, ref)
    require(row is not None and row[1:3] == (7, 1) and row[4:6] == (2, ref.encode()), "logical receipt binding")
    expected = expected_markdown(ref)
    digest = hashlib.sha256(expected.encode()).hexdigest()
    require(json.loads(row[6]) == {"note_id": note, "digest": digest} and row[7] == note.encode(),
            "receipt digest differs from the prepared note")
    listed = json.loads(env.ok("knowledge", "list", *scope(env), "--category", "chat-log", "--output", "json").stdout)
    require([n["id"] for n in listed["notes"]] == [note] and listed["version"] == "5", "one selected note and version")
    ordinary = json.loads(env.ok("knowledge", "list", *scope(env, library="research", notebook="chat-log"),
                                  "--category", "chat-log", "--output", "json").stdout)
    require([n["id"] for n in ordinary["notes"]] == ["4"], "ordinary archive changed")
    frame = b"handover-call-v1/" + b"".join(len(b).to_bytes(8, "big") + b for b in (row[0], row[3]))
    tag = hashlib.sha256(frame).hexdigest()
    metadata, _, exported = env.seed("export-handover", LIBRARY, NOTEBOOK, "topic:ops", note).partition("\n")
    require(exported == expected and metadata == "handover-v1\t" + tag,
            "scoped export or publication tag differs")
    shown = env.show(ref)
    require(shown["status"] == "Closed" and shown["closed_at"] and len(shown["turns"]) == 2, "real close")
    require(env.rows()["close_hooks"] == [(7, ref.encode(), int(note))], "exactly one close hook")
    env.keeps_no_secret(MARKER)
    return row, shown


def barrier(require, env, ref, binary, when, rival, *, cut=None):
    variables = dict(env.variables(), RESEARCH_HANDOVER_BARRIER=when)
    if cut is not None:
        variables["RESEARCH_TEST_CUT"] = cut
    with subprocess.Popen([str(binary), *selection(ref)], env=variables, cwd=env.root / "home",
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as child:
        try:
            ready, _, _ = select.select([child.stderr], [], [], 60)
            require(ready and child.stderr.readline() == when + "\n", f"handover barrier missed {when}")
            rival()
            out, err = child.communicate("\x01", timeout=60)
            return child.returncode, out, err
        finally:
            if child.poll() is None:
                child.kill()
                child.communicate(timeout=10)


def recovery(env_factory, require, cut_binary):
    for point in ("after_handover_claim", "after_handover_publish", "after_handover_commit"):
        env = env_factory(point)
        ref, _ = prepare(env, require)
        before = image(env)
        cut_at(require, env, point, ref)
        cut_image = image(env)
        original = logical(env, ref)
        require(original is not None and original[4] == (2 if point.endswith("commit") else 1),
                "cut has the expected pending or done marker")
        require((before == cut_image) == point.endswith("claim"), "effect occurred on wrong side of cut")
        refuse(require, env, CONFLICT, ref, ("research", "close", ref))
        refuse(require, env, CONFLICT, ref, ("research", "promote", ref, "--title", "must not duplicate"))
        options = {} if point.endswith("claim") else {"cut": "before_handover_ingest"}
        note = env.ok(*selection(ref), **options).stdout.strip()
        row, shown = witness(require, env, ref, note)
        require(row[3] == original[3], "retry replaced the immutable plan")
        if not point.endswith("claim"):
            require(image(env) == cut_image, "lost acknowledgement replay rewrote the knowledge image")
        if point.endswith("commit"):
            require(row == original, "done replay rewrote the immutable receipt")
        again = env.ok(*selection(ref), cut="before_handover_ingest").stdout
        require(again == note + "\n" and witness(require, env, ref, note) == (row, shown), "replay changed close")

    older = env_factory("handover-v1-store")
    ref, _ = prepare(older, require)
    with closing(sqlite3.connect(older.root / "store" / "research.db")) as db, db:
        db.executescript("DROP TABLE attempts; DROP TABLE removals; PRAGMA user_version=1;")
    note = older.ok(*selection(ref)).stdout.strip()
    witness(require, older, ref, note)
    with closing(sqlite3.connect(older.root / "store" / "research.db")) as db:
        require(db.execute("PRAGMA user_version").fetchone() == (3,), "v1 store was not upgraded at claim")

    full = env_factory("handover-note-id-bound")
    ref, _ = prepare(full, require)
    full.seed("note", str((1 << 63) - 1), "# last representable note")
    refuse(require, full, UNCERTAIN, ref)
    require(logical(full, ref) is None, "ID overflow claimed a publication")

    armed = env_factory("handover-armed")
    ref, _ = prepare(armed, require)
    before = image(armed)
    cut_at(require, armed, "before_handover_ingest", ref)
    require(image(armed) == before and logical(armed, ref)[6] == b"handover-sending-v1", "ingest tripwire missed")
    refuse(require, armed, UNCERTAIN, ref)

    contended = env_factory("handover-contended")
    ref, _ = prepare(contended, require)

    def losing_writers():
        rotate = contended.run(*source_args(contended, "rotate", 1, notebook="other"))
        require(rotate.returncode == 1 and "source-busy" in rotate.stderr + rotate.stdout, "K1 writer invaded the fence")
        refuse(require, contended, BUSY, ref)
        refuse(require, contended, CONFLICT, ref, ("research", "close", ref))
        refuse(require, contended, CONFLICT, ref, ("research", "promote", ref, "--title", "pending"))

    status, out, err = barrier(require, contended, ref, cut_binary, "handover_before_ingest", losing_writers)
    require(status == 0 and err == "", f"winning fenced close failed: {status} {err}")
    witness(require, contended, ref, out.strip())


def rivals(env_factory, require, cut_binary):
    for move in ("rotate", "revoke", "remove-grant", "replace-grant", "replace-directory", "replace-research"):
        env = env_factory("handover-" + move)
        ref, fields = prepare(env, require)
        observed = []

        def change():
            if move == "rotate":
                env.ok(*source_args(env, "rotate", 1, notebook="other"))
            elif move == "revoke":
                env.ok(*source_args(env, "revoke", 1))
            elif move in ("remove-grant", "replace-grant"):
                install(env, None if move == "remove-grant" else fields)
            else:
                name = "knowledge" if move == "replace-directory" else "store"
                directory = env.root / name
                old = directory.rename(env.root / (name + "-old"))
                directory.mkdir(mode=0o700)
                for path in old.iterdir():
                    new = directory / path.name
                    new.write_bytes(path.read_bytes())
            observed.append(baseline(env))

        result = barrier(require, env, ref, cut_binary, "handover_after_capture", change,
                         cut="before_handover_ingest")
        require(result == (1, "", f"noko: {REFUSED}\n"), f"{move} after capture: {result}")
        require(baseline(env) == observed[0] and logical(env, ref) is None, f"{move} accessed the target")


    published = env_factory("handover-revoked-after-ingest")
    ref, _ = prepare(published, require)
    before = image(published)

    def revoke_unlocked():
        published.ok(*source_args(published, "revoke", 1))

    result = barrier(require, published, ref, cut_binary, "handover_after_ingest_unlock", revoke_unlocked)
    require(result == (1, "", f"noko: {REFUSED}\n"), "revocation after ingest did not fence reconciliation")
    require(image(published) != before and not published.rows()["close_hooks"] and logical(published, ref)[4] == 1,
            "revocation after ingest did not retain only pending evidence")
    refuse(require, published, REFUSED, ref)

    removed = env_factory("handover-removed-before-ack")
    ref, _ = prepare(removed, require)

    def remove_committed():
        removed.ok("research", "--remove", ref)

    result = barrier(require, removed, ref, cut_binary, "handover_after_commit", remove_committed)
    require(result == (1, "", f"noko: {REFUSED}\n"), "removed thread disclosed a committed receipt")
    require(logical(removed, ref)[4] == 2 and len(removed.rows()["close_hooks"]) == 1,
            "removal disturbed retained handover evidence")
    refuse(require, removed, REFUSED, ref)


def corruptions(env_factory, require):
    for kind in ("foreign", "tombstone", "version", "digest", "receipt", "missing-receipt"):
        env = env_factory("handover-" + kind)
        ref, _ = prepare(env, require)
        before = "after_handover_commit" if kind in ("receipt", "missing-receipt") else "after_handover_claim"
        cut_at(require, env, before, ref)
        if kind in ("foreign", "tombstone", "version"):
            note = str(env.rows()["archive_intents"][0][2])
            if kind == "foreign":
                env.seed("foreign-handover", note, LIBRARY, NOTEBOOK, "topic:ops", expected_markdown(ref))
            elif kind == "version":
                env.seed("note", str(int(note) + 1), "# other version")
            else:
                args = scope(env)
                for verb, version, revision in (("create", 4, 0), ("delete", 5, 1)):
                    consent = ["--actor", "user", "--version", str(version), "--revision", str(revision),
                               "--confirm", verb, "user", note, LIBRARY, NOTEBOOK, "topic", "topic:ops",
                               str(version), str(revision)]
                    extra = ["--stdin"] if verb == "create" else []
                    env.ok("knowledge", verb, note, *args, *consent, *extra,
                           stdin="foreign" if extra else None)
            refuse(require, env, UNCERTAIN, ref)
        else:
            with closing(sqlite3.connect(env.root / "store" / "research.db")) as db, db:
                if kind == "digest":
                    db.execute("UPDATE turns SET body=? WHERE thread=? AND role=1", (b"changed", ref.encode()))
                elif kind == "receipt":
                    db.execute("UPDATE requests SET json=? WHERE id=?", (b"bad receipt", logical(env, ref)[0]))
                else:
                    db.execute("DELETE FROM requests WHERE id=?", (logical(env, ref)[0],))
            refuse(require, env, CONFLICT, ref)
            if kind == "missing-receipt":
                refuse(require, env, CONFLICT, ref, ("research", "close", ref))


def scoped_handover_sink(env_factory, require, cut_binary):
    env, foreign = env_factory("handover-east"), env_factory("handover-other")
    ref, fields = prepare(env, require)
    foreign_ref, _ = prepare(foreign, require)
    foreign_before = baseline(foreign)
    calls = len(env.launches())
    result = env.ok(*selection(ref))
    require(result.stdout == "5\n" and result.stderr == "", "selected close did not publish the expected numeric ID")
    row, shown = witness(require, env, ref, "5")
    require(baseline(foreign) == foreign_before and len(env.launches()) == calls, "close launched an agent or touched the other store")

    for index, value in enumerate(("handover-read-v1", "0", "1", "1", "1", "1", "8", foreign_ref,
                                   "topic:foreign", "west", "2", "another-library", "another-notebook")):
        changed = list(fields)
        changed[index] = value if value != fields[index] else "9999"
        install(env, changed)
        refuse(require, env, REFUSED, ref)
    # Same capability bytes installed again are a different grant.
    install(env, fields)
    refuse(require, env, REFUSED, ref)
    require(logical(env, ref) == row and env.show(ref) == shown, "revoked retry changed durable evidence")

    fresh = env_factory("handover-denials")
    fresh_ref, correct = prepare(fresh, require)
    crossed = asked(fresh, "foreign")
    same_topic = asked(fresh)
    refuse(require, fresh, REFUSED, crossed)
    refuse(require, fresh, REFUSED, same_topic)
    refuse(require, fresh, REFUSED, fresh_ref, selection(fresh_ref, generation=2))
    refuse(require, fresh, REFUSED, fresh_ref, variables=dict(fresh.variables(), NOKO_RESEARCH_MAINBOT="8"))
    refuse(require, fresh, "research host binding unavailable", fresh_ref,
           variables=dict(fresh.variables(), NOKO_RESEARCH_WRITE="0"))
    refuse(require, fresh, REFUSED, fresh_ref, variables=dict(fresh.variables(), NOKO_RESEARCH_KNOWLEDGE=str(foreign.root / "knowledge")))
    for alias, topic in (("topicless", None), ("general", "topic:general")):
        fresh.ok(*source_args(fresh, "create", 0, name=alias, topic=topic))
        install(fresh, grant_fields(fresh, fresh_ref, name=alias, topic=topic or "topic:ops"))
        refuse(require, fresh, REFUSED, fresh_ref, selection(fresh_ref, name=alias))
    install(fresh, None)
    refuse(require, fresh, REFUSED, fresh_ref)
    install(fresh, correct)
    fresh.ok("research", "close", fresh_ref)
    refuse(require, fresh, CONFLICT, fresh_ref)
    require(baseline(foreign) == foreign_before, "foreign store modified")

    recovery(env_factory, require, cut_binary)
    rivals(env_factory, require, cut_binary)
    corruptions(env_factory, require)

    revoked = env_factory("handover-revoked-replay")
    ref, _ = prepare(revoked, require)
    cut_at(require, revoked, "after_handover_commit", ref)
    revoked.ok(*source_args(revoked, "revoke", 1))
    refuse(require, revoked, REFUSED, ref)
