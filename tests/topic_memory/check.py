"""Offline topic-memory acceptance against the root CLI and typed adapter."""
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import shutil
import subprocess
import sys

TOKEN = "sk-abcdefgh123456"
REGISTERED = "sample-registered-secret"
SECTIONS = ("Instructions", "Preferences", "Notes", "History")
BOT = 42


def doc(**sections):
    return "".join(
        f"## {name}\n" + "".join(
            "- " + json.dumps({"id": key, "text": value}, ensure_ascii=False, separators=(",", ":")) + "\n"
            for key, value in sections.get(name.lower(), ())
        )
        for name in SECTIONS
    ).encode()


def assert_clean(data):
    for secret in (TOKEN, REGISTERED):
        raw = secret.encode()
        # Literal index formats may encode each UTF-8 byte or Unicode scalar.
        digits = str.maketrans("0123456789abcdef", "!#$%&()*+,-./:;=")
        encoded = "".join("~" + f"{ord(x):06x}".translate(digits) for x in secret).encode()
        spellings = (raw, encoded)
        assert not any(spelling in data for spelling in spellings), "secret in durable or disclosed bytes"


def private(path):
    path.mkdir(mode=0o700)
    return path.resolve()


def tree(path):
    return {p.relative_to(path): p.read_bytes() for p in path.rglob("*") if p.is_file()}


def visible_files(path):
    return {name: data for name, data in tree(path).items() if not name.name.endswith(".stage")}


class World:
    def __init__(self, root, noko, consumer):
        self.root = private(root)
        self.home = private(self.root / "home")
        self.topics = private(self.root / "topics")
        self.index = private(self.root / "index")
        self.noko, self.consumer = noko, consumer
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.root),
                    "TMP": str(self.root), "TEMP": str(self.root)}

    def call(self, *argv, data=b"", mode=None, expected=0, reason=None):
        actual = [self.consumer, mode, *argv] if mode else [self.noko, *argv]
        result = subprocess.run(list(map(str, actual)), input=data, capture_output=True,
                                cwd=self.root, env=self.env, timeout=60)
        assert_clean(result.stdout + result.stderr)
        assert result.returncode == expected, (argv[:6], result.returncode, result.stdout[:200], result.stderr)
        if expected == 0:
            assert not result.stderr, result.stderr
        else:
            assert not result.stdout, result.stdout[:200]
            if reason:
                assert reason.encode() in result.stderr, result.stderr
        return result.stdout

    def policy(self, action, topic, revision, *options):
        out = self.call("topic", action, "--store", self.topics, "--topic", "topic:" + topic, "--bot", BOT,
                        "--profile", "local", "--target", "local", "--operation", "noko.topic." + action,
                        "--write", "--expected", revision, *options)
        return json.loads(out)["topic"]["revision"]

    def create(self, *topics):
        for i, topic in enumerate(topics):
            assert self.policy("create", topic, 0, "--title", f"Topic {topic}", "--order", i) == 1

    def memory(self, action, topic="a", policy=1, *options, bot=BOT, mode=None, **kwargs):
        prefix = ["memory", "topic"] if mode is None else []
        return self.call(*prefix, action, "--topics", self.topics, "--bot", bot, "--topic",
                         "topic:" + topic, "--revision", policy, *options, mode=mode, **kwargs)

    def change(self, action, revision, head, request, *, topic="a", policy=1, origin=None, consent=True,
               operation=None, **kwargs):
        suffix = "." + origin if origin in ("correction", "review") else ""
        options = ["--profile", "local", "--target", "local", "--expected", revision, "--head", head,
                   "--request", request, "--operation", operation or "noko.memory.topic." + action + suffix]
        if consent:
            options += ["--write"]
        if origin:
            options += ["--origin", origin]
        return self.memory(action, topic, policy, *options, **kwargs)

    def search(self, action, grants=(("a", 1), ("b", 1)), *, term="東京", bot=BOT, mode=None, **kwargs):
        prefix = ["search-index"] if mode is None else []
        options = [item for topic, revision in grants for item in ("--grant", "topic:" + topic, revision)]
        query = [term] if action == "query" else []
        return self.call(*prefix, action, "--topic-memory", self.topics, "--bot", bot, *options,
                         "--index", self.index, "--output", "json", *query, mode=mode, **kwargs)

    def check_bytes(self):
        for value in (*tree(self.topics).values(), *tree(self.index).values()):
            assert_clean(value)


def topic_memory_roundtrip(root, noko, consumer):
    w = World(root, noko, consumer)
    w.create("a", "b")
    assert w.memory("export") == doc()
    one = doc(instructions=[("rule", "initial")], notes=[("1", "first")])
    two = doc(instructions=[("rule", "corrected")], notes=[("1", "first")])
    # The protected literals enter as decoded JSON strings, including an escape.
    raw = doc(instructions=[("rule", "corrected")], notes=[(REGISTERED, "東京 " + TOKEN + " " + REGISTERED)])
    raw = raw.replace(REGISTERED.encode(), b"sample-registered-\\u0073ecret", 1)
    redacted = doc(instructions=[("rule", "corrected")], notes=[("[REDACTED]", "東京 [REDACTED] [REDACTED]")])
    assert json.loads(w.change("edit", 0, 0, 1, data=one))["revision"] == 1
    assert json.loads(w.change("edit", 1, 1, 2, origin="correction", data=two))["head"] == 2
    receipt = w.change("edit", 2, 2, 3, origin="review", mode="review", data=raw)
    assert json.loads(receipt)["origin"] == "review"
    assert w.memory("export") == redacted
    show = json.loads(w.memory("show"))
    assert (show["head"], show["revision"], show["document"].encode()) == (3, 3, redacted)
    history = json.loads(w.memory("history"))["changes"]
    assert [row["revision"] for row in history] == [1, 2, 3]
    assert [row["origin"] for row in history] == ["user", "correction", "review"]
    assert [row["before"].encode() for row in history] == [doc(), one, two]
    assert [row["after"].encode() for row in history] == [one, two, redacted]
    assert all(row["principal"] == BOT and row["policy"] == 1 for row in history)
    diff = json.loads(w.memory("diff", "a", 1, "--from", 1, "--to", 3))
    assert diff["before"].encode() == one and diff["after"].encode() == redacted
    assert diff["changed"] == {"Instructions": ["rule"], "Preferences": [], "Notes": ["1", "[REDACTED]"], "History": []}
    assert w.change("edit", 2, 2, 3, origin="review", mode="review", data=raw) == receipt
    undo_receipt = w.change("undo", 3, 3, 4)
    undo = json.loads(undo_receipt)
    receipt_fields = ("principal", "policy", "request", "action", "origin", "revision", "head")
    assert undo["subject"] == "topic:a"
    assert tuple(undo[key] for key in receipt_fields) == (BOT, 1, 4, "undo", "user", 4, 2)
    assert w.memory("export") == two and w.memory("export", "b") == doc()
    rows4 = json.loads(w.memory("history"))["changes"]
    assert len(rows4) == 4 and rows4[:3] == history
    undo_row = rows4[-1]
    assert all(undo_row[key] == undo[key] for key in receipt_fields)
    assert undo_row["oldHead"] == 3
    assert undo_row["before"].encode() == redacted == rows4[2]["after"].encode()
    assert undo_row["after"].encode() == two == rows4[1]["after"].encode()
    show = json.loads(w.memory("show"))
    assert (show["revision"], show["head"], show["document"].encode()) == (4, 2, two)

    def check_diff(rows, start, end, before, after, notes):
        result = json.loads(w.memory("diff", "a", 1, "--from", start, "--to", end))
        fields = ("subject", "principal", "policy", "from", "to")
        assert tuple(result[key] for key in fields) == ("topic:a", BOT, 1, start, end)
        assert result["before"].encode() == before == rows[start - 1]["after"].encode()
        assert result["after"].encode() == after == rows[end - 1]["after"].encode()
        assert result["changed"] == {"Instructions": [], "Preferences": [], "Notes": notes, "History": []}
        return result

    undo_diff = check_diff(rows4, 3, 4, redacted, two, ["[REDACTED]", "1"])
    check_diff(rows4, 2, 4, two, two, [])
    assert w.change("edit", 2, 2, 3, origin="review", mode="review", data=raw) == receipt
    branch = doc(instructions=[("rule", "corrected")], notes=[("1", "branch")])
    assert json.loads(w.change("edit", 4, 2, 5, data=branch))["head"] == 4
    rows5 = json.loads(w.memory("history"))["changes"]
    assert len(rows5) == 5 and rows5[:4] == rows4
    branch_row = rows5[-1]
    branch_fields = ("revision", "request", "action", "origin", "principal", "policy", "oldHead", "head")
    assert tuple(branch_row[key] for key in branch_fields) == (5, 5, "edit", "user", BOT, 1, 2, 4)
    assert branch_row["before"].encode() == two == undo_row["after"].encode()
    assert branch_row["after"].encode() == branch
    assert check_diff(rows5, 3, 4, redacted, two, ["[REDACTED]", "1"]) == undo_diff
    check_diff(rows5, 4, 5, two, branch, ["1"])

    before_retry = tree(w.topics)
    assert w.change("undo", 3, 3, 4) == undo_receipt
    assert tree(w.topics) == before_retry
    show = json.loads(w.memory("show"))
    assert (show["revision"], show["head"], show["document"].encode()) == (5, 4, branch)
    assert w.memory("export") == branch == branch_row["after"].encode()
    w.change("undo", 5, 4, 6)
    assert json.loads(w.change("redo", 6, 2, 7))["head"] == 4
    assert w.memory("export") == branch
    w.check_bytes()


def bot_memory_authority(root, noko, consumer):
    w = World(root, noko, consumer)
    w.create("a", "b")
    original = doc(instructions=[("rule", "original")], notes=[("1", "neutral")])
    changed = doc(instructions=[("rule", "replacement")], notes=[("1", "neutral")])
    w.change("edit", 0, 0, 1, data=original)
    w.change("edit", 1, 1, 2, data=changed)
    w.change("edit", 0, 0, 1, topic="b", data=original)
    before = tree(w.topics)
    w.change("edit", 2, 2, 3, mode="review", origin="review", data=original, expected=1, reason="authority")
    w.change("undo", 2, 2, 3, mode="review", origin="review", expected=1, reason="authority")
    w.change("edit", 2, 2, 3, mode="review", origin="correction", data=changed, expected=2)
    w.change("edit", 1, 1, 3, data=original, expected=1, reason="stale")
    w.change("edit", 2, 2, 3, bot=99, expected=1, reason="authority")
    w.change("edit", 2, 2, 3, consent=False, expected=2)
    w.change("edit", 2, 2, 3, operation="noko.memory.topic.undo", expected=2)
    w.memory("show", "a", 1, "--bot", BOT, expected=2)
    assert tree(w.topics) == before
    other = World(w.root / "other", noko, consumer)
    other.create("a", "b")
    shutil.copytree(w.topics / "topic-memory-v1", other.topics / "topic-memory-v1")
    other.memory("history", expected=1, reason="corrupt")
    assert w.policy("pause", "a", 1) == 2
    w.change("edit", 1, 1, 2, data=changed, expected=1)
    w.change("undo", 2, 2, 3, policy=2, expected=1)
    assert w.policy("resume", "a", 2) == 3
    w.memory("show", expected=1)
    assert json.loads(w.memory("show", "a", 3))["revision"] == 2
    assert visible_files(w.topics)[Path("topic-memory-v1/a.img")] == before[Path("topic-memory-v1/a.img")]
    assert w.memory("export", "b") == original

    # Same-base race. Exactly one publishes, with busy or stale for the loser.
    def racer(request):
        try:
            return w.change("edit", 2, 2, request, policy=3, data=original)
        except AssertionError as error:
            row = error.args[0]
            assert isinstance(row, tuple) and row[1] == 1 and row[2] == b""
            assert b"busy" in row[3] or b"stale" in row[3], row
            return None

    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(racer, (30, 31)))
    assert sum(item is not None for item in results) == 1
    assert len(json.loads(w.memory("history", "a", 3))["changes"]) == 3

    # Native cuts are actual process exits. The staged candidate contains
    # normalized bytes and never becomes a read-side intent.
    secret = doc(notes=[("1", "new " + TOKEN)])
    redacted = doc(notes=[("1", "new [REDACTED]")])
    before = visible_files(w.topics)
    w.change("edit", 3, 3, 32, policy=3, mode="precut", data=secret, expected=87)
    assert visible_files(w.topics) == before
    assert w.memory("export", "a", 3) == original
    w.check_bytes()
    w.change("edit", 3, 3, 32, policy=3, mode="postcut", data=secret, expected=87)
    assert w.memory("export", "a", 3) == redacted
    committed = w.change("edit", 3, 3, 32, policy=3, data=secret)
    assert committed == w.change("edit", 3, 3, 32, policy=3, data=secret)
    assert json.loads(committed)["revision"] == 4
    w.change("edit", 3, 3, 32, policy=3, data=changed, expected=1, reason="conflict")
    w.change("edit", 4, 4, 33, policy=3, mode="sync", data=original, expected=1, reason="uncertain")
    assert json.loads(w.memory("show", "a", 3))["revision"] == 5
    w.change("edit", 4, 4, 33, policy=3, mode="sync", data=original, expected=1, reason="uncertain")
    assert json.loads(w.change("edit", 4, 4, 33, policy=3, data=original))["revision"] == 5
    assert w.policy("pause", "a", 3) == 4
    w.change("edit", 4, 4, 33, policy=3, data=original, expected=1)
    assert w.memory("export", "b") == original
    w.check_bytes()


def topic_memory_limits(root, noko, consumer):
    w = World(root, noko, consumer)
    w.create("a")
    full = doc(notes=[("k" * 4000, "😀" * 1000)] + [(str(x), "") for x in range(449)],
               history=[("h" + str(x), "") for x in range(50)])
    malformed = (
        doc(notes=[("k", "x" * 4001)]), doc(notes=[("k" * 4001, "")]),
        doc(notes=[(str(x), "") for x in range(501)]), doc(history=[(str(x), "") for x in range(51)]),
        doc(notes=[("duplicate", "")], history=[("duplicate", "x")]),
        doc(notes=[(TOKEN, ""), ("[REDACTED]", "")]), doc(notes=[("", "x")]),
        doc(notes=[("k", "x")]).replace(b'"id":"k"', b'"id":"j","id":"k"'),
        doc(notes=[("k", "x")]).replace(b'"id":"k"', b'"unknown":"k"'),
        doc(notes=[("k", "x")]).replace(b'"x"', b'"\\uD800"'),
        doc(notes=[("k", "x")]).replace(b'"x"', b'"\xff"'),
        doc().replace(b"Instructions", b"Notes"), doc().rstrip(b"\n"), b"x" * (32 * 1024 * 1024 + 1),
    )
    before = tree(w.topics)
    for data in malformed:
        w.change("edit", 0, 0, 1, data=data, expected=1)
        assert tree(w.topics) == before
    w.change("edit", 0, 0, 1, data=full)
    assert w.memory("export") == full
    w.check_bytes()


def stale_undo_revoked_source(root, noko, consumer, fixture):
    w = World(root, noko, consumer)
    w.create("a", "b")
    first, second = doc(notes=[("1", "neutral")]), doc(notes=[("1", "東京 " + TOKEN)])
    for topic in ("a", "b"):
        w.change("edit", 0, 0, 1, topic=topic, data=first)
        w.change("edit", 1, 1, 2, topic=topic, data=second)

    raw, workflow, notes, board = [private(w.root / name) for name in ("raw", "workflow", "notes", "board")]
    raw_scope = ["--store", raw, "--scope", "w", "--key", "1"]
    w.call("memory", "put", *raw_scope, "--expected", 0, "--delivery", "d1", data=b"raw")
    w.call("memory", "save", "m", "--memory-root", workflow, "--workflow-id", "w", "--payload-json", '"workflow"')
    spec = w.root / "note.tsv"
    spec.write_text("note\t1\ta\t-\t# 東京 note\n")
    subprocess.run([fixture, board, notes, spec], env=w.env, cwd=w.root, check=True, capture_output=True, timeout=60)
    note_scope = ["--knowledge", notes, "--note-scope", "lib", "book", "a"]
    w.call("search-index", "rebuild", "--index", w.index, *note_scope)
    note_index = tree(w.index)
    independent = [tree(path) for path in (raw, workflow, notes, board)]
    note_query = ("--output", "json", "東京")
    assert len(json.loads(w.call("search", *note_scope, *note_query))["results"]) == 1

    rebuilt = json.loads(w.search("rebuild", (("b", 1), ("a", 1))))
    assert rebuilt["docs"] == 2 and rebuilt["generation"] == 1
    results = json.loads(w.search("query"))["results"]
    assert {(result["topic"], result["id"]) for result in results} == {("topic:a", "1"), ("topic:b", "1")}
    assert all("東京" in result["snippet"] for result in results)
    w.search("query", (("a", 1),), expected=1)
    w.search("query", mode="narrow", expected=1)
    w.search("query", mode="missing-authority", expected=1)
    w.search("query", mode="revoke", expected=1)
    w.search("query", mode="unname", expected=1)
    generation = w.index / "topic-memory-index-v1"
    assert (generation / "moved").is_dir() and not (generation / "gen-1").exists()
    (generation / "moved").rename(generation / "gen-1")
    index_before = tree(w.index)
    w.search("rebuild", mode="revoke", expected=1)
    # Compare every preexisting published byte; failed generation staging is
    # allowed, but it cannot replace the reader's visible generation.
    assert all(tree(w.index).get(name) == value for name, value in index_before.items())
    w.change("undo", 1, 1, 3, expected=1, reason="stale")
    w.change("undo", 2, 2, 3)
    assert w.memory("export") == first
    history = json.loads(w.memory("history"))["changes"]
    assert [(x["revision"], x["head"]) for x in history] == [(1, 1), (2, 2), (3, 1)]
    assert history[1]["after"] == "## Instructions\n## Preferences\n## Notes\n- {\"id\":\"1\",\"text\":\"東京 [REDACTED]\"}\n## History\n"
    w.search("query", expected=1)
    w.search("rebuild")
    assert [(hit["topic"], hit["id"]) for hit in json.loads(w.search("query"))["results"]] == [("topic:b", "1")]

    w.change("redo", 3, 1, 4)
    w.change("undo", 2, 2, 5, expected=1, reason="stale")
    w.change("undo", 4, 2, 5)
    assert w.memory("export") == first
    # B changes below A's maximum memory revision. The vector must still change.
    w.search("rebuild")
    w.change("edit", 2, 2, 3, topic="b", data=first)
    w.search("query", expected=1)
    w.search("rebuild")
    w.search("query", bot=99, expected=1)
    w.policy("pause", "a", 1)
    w.change("redo", 5, 1, 6, policy=2, expected=1)
    w.search("query", (("a", 2), ("b", 1)), expected=1)
    assert w.policy("resume", "a", 2) == 3
    w.search("query", expected=1)
    w.search("query", (("a", 3), ("b", 1)), expected=1)

    assert w.call("memory", "get", *raw_scope) == b"raw"
    record = w.call("memory", "show-version", "m", "--memory-root", workflow, "--record-id", 1, "--version", 1)
    assert json.loads(record)["record"]["payload"] == "workflow"
    assert len(json.loads(w.call("search", *note_scope, *note_query))["results"]) == 1
    query = w.call("search-index", "query", "--index", w.index, *note_scope, *note_query)
    assert [hit["doc_key"] for hit in json.loads(query)["results"]] == ["note:00000000000000000001"]
    assert all(tree(w.index).get(name) == value for name, value in note_index.items())
    assert independent == [tree(path) for path in (raw, workflow, notes, board)]
    w.check_bytes()


def unpack(value):
    if isinstance(value, dict):
        if list(value) == ["#bigint"]:
            return int(value["#bigint"])
        return {key: unpack(item) for key, item in value.items()}
    if isinstance(value, list):
        return [unpack(item) for item in value]
    return value


def replay(root, noko, consumer, itf):
    w = World(root, noko, consumer)
    topics = ("a", "b")
    w.create(*topics)
    states = unpack(json.loads(Path(itf).read_text())["states"])
    assert len(states) == 18 and states[0]["status"] == "Init", len(states)
    for state in states:
        request, status = state["input"], state["status"]
        action, topic = request["op"], topics[request["topic"]]
        expected = 0 if status in ("Ok", "Replay") else 1
        if action in ("pause", "resume"):
            assert w.policy(action, topic, request["policy"]) == state["subjects"][request["topic"]]["policy"]
        elif action == "rebuild":
            w.search(action, expected=expected)
        elif action == "query":
            output = w.search(action, expected=expected)
            if not expected:
                ids = sorted(hit["topic"] for hit in json.loads(output)["results"])
                assert ids == ["topic:" + topics[i] for i in state["visible"]], state
        elif action != "init":
            review = request["review"]
            reason = {"Denied": "authority", "Conflict": "conflict", "Stale": "stale", "Missing": "missing"}.get(status)
            data = model_document(request["rule"], request["text"]) if action == "edit" else b""
            output = w.change(action, request["rev"], request["head"], request["delivery"], topic=topic,
                              data=data, expected=expected, reason=reason, origin="review" if review else None)
            if not expected:
                receipt = json.loads(output)
                assert [receipt["head"], receipt["revision"]] == state["reply"], state
        for key, subject in zip(topics, state["subjects"], strict=True):
            if not subject["active"]:
                w.memory("show", key, subject["policy"], expected=1)
                continue
            shown = json.loads(w.memory("show", key, subject["policy"]))
            assert (shown["head"], shown["revision"]) == (subject["head"], subject["rev"]), state
            selected = subject["versions"][subject["head"]]
            document = model_document(selected["rule"], selected["text"]) if subject["head"] else doc()
            assert shown["document"].encode() == document, state
            history = json.loads(w.memory("history", key, subject["policy"]))["changes"]
            observed = [(entry["request"], entry["revision"], entry["head"]) for entry in history]
            assert observed == [(r["request"]["delivery"], r["revision"], r["head"]) for r in subject["receipts"]]
    print(f"topic-memory replay completed {len(states)} states", flush=True)


def model_document(rule, text):
    return doc(instructions=[("rule", str(rule))] if rule else [], notes=[("1", "東京" if text else "neutral")])


def main():
    mode, root, noko, consumer, *rest = sys.argv[1:]
    if mode == "replay":
        replay(Path(root) / "replay", noko, consumer, *rest)
        return
    assert mode in ("history", "search"), mode
    cases = (topic_memory_roundtrip, bot_memory_authority, topic_memory_limits) if mode == "history" else (stale_undo_revoked_source,)
    for case in cases:
        case(Path(root) / case.__name__, noko, consumer, *rest)
        print(f"passed {case.__name__}", flush=True)
    noun = "case" if len(cases) == 1 else "cases"
    print(f"topic-memory {mode} completed {len(cases)} {noun}", flush=True)


if __name__ == "__main__":
    main()
