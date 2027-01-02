"""Acceptance of `noko research` against real debug and speed executables.

Ports research_show_json_schema, research_answer_and_close_archives and
research_promote_creates_board_item from the pinned tests and extends them.
Every store, home and process is a synthetic fixture under one private
directory. The agent is the offline flowrun fixture reached through the
production Claude Code adapter.

usage: check.py NOKO CUT_NOKO SEED PRIVATE_DIR
"""
from contextlib import closing
import json
import os
from pathlib import Path
import shutil
import signal
import sqlite3
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
NOKO, CUT_NOKO, SEED, BASE = (Path(a).resolve() for a in sys.argv[1:5])
EVIDENCE = "evidence found"
# Written out here, not read from the sources, so a changed instruction is noticed.
SYSTEM_PROMPT = (
    "Answer the research question from the supplied snippets and drone_outputs only. "
    "Reply with exactly one JSON object and no other text. "
    "Fields: answer_markdown (string), cited_doc_keys (array of supplied doc_key strings), "
    "needs_research_drone (boolean), research_plan (string). "
    "If they are not enough, set needs_research_drone to true and write in research_plan the complete task "
    "for one read-only agent; its answer is then added to drone_outputs. "
    "At most two drones run per question. Otherwise research_plan is an empty string."
)


def require(ok, detail):
    if not ok:
        raise AssertionError(detail)


def sent_request(stdin):
    """Check the agent's stdin envelope and decode the user request it carries.

    The pinned adapter contract is one JSON line holding one user message: an
    instructions text block followed by a separate request text block.
    """
    require(stdin.endswith("\n") and stdin.count("\n") == 1, "stdin is not one record line")
    record = json.loads(stdin)
    require(set(record) == {"type", "message"} and record["type"] == "user", "record envelope")
    message = record["message"]
    require(set(message) == {"role", "content"} and message["role"] == "user", "message envelope")
    blocks = message["content"]
    require(isinstance(blocks, list) and len(blocks) == 2, "text block count")
    for block in blocks:
        require(set(block) == {"type", "text"} and block["type"] == "text" and isinstance(block["text"], str),
                "text block shape")
    instructions, user = (block["text"] for block in blocks)
    require(instructions == "Instructions:\n" + SYSTEM_PROMPT, "instructions block")
    request = json.loads(user)
    require(set(request) == {"question", "snippets", "drone_outputs"}, "request fields")
    # Every case that reads a request here has asked for no drone.
    require(request["drone_outputs"] == [], "drone outputs of a first turn")
    return request


def block_negatives(stdin):
    """Swapped, merged or dropped blocks of a real record must be refused."""
    record = json.loads(stdin)
    instructions, user = record["message"]["content"]
    merged = {"type": "text", "text": instructions["text"] + user["text"]}
    for name, blocks, message in (
        ("swapped", [user, instructions], "instructions block"),
        ("merged", [merged], "text block count"),
        ("without instructions", [user], "text block count"),
        ("without request", [instructions], "text block count"),
    ):
        changed = dict(record, message=dict(record["message"], content=blocks))
        try:
            sent_request(json.dumps(changed) + "\n")
        except AssertionError as error:
            require(str(error) == message, f"{name} blocks: refused for {error}")
        else:
            raise AssertionError(f"{name} blocks were accepted")


class Env:
    binary = NOKO

    def __init__(self, name, seed=True):
        self.root = BASE / name
        self.root.mkdir(mode=0o700)
        for sub in ("store", "topics", "knowledge", "board", "cwd", "agenthome", "bin", "home", "xdg", "tmp"):
            (self.root / sub).mkdir(mode=0o700)
        self.agent = self.root / "bin" / "claude"
        fixture = (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text()
        self.agent.write_text(f"#!{sys.executable}\n" + fixture)
        self.agent.chmod(0o700)
        self.answer(EVIDENCE)
        # The model is the user's configured default for claude-code.
        config = self.root / "home" / ".noko" / "nokoapp"
        config.mkdir(mode=0o700, parents=True)
        os.chmod(self.root / "home" / ".noko", 0o700)
        (config / "models.conf").write_text("format=noko-models-1\nrevision=1\nroute=claude-code\nuser=fake-claude-default\n")
        os.chmod(config / "models.conf", 0o600)
        if seed:
            self.seed("setup")

    def variables(self):
        names = {"STORE": "store", "TOPICS": "topics", "KNOWLEDGE": "knowledge", "BOARD": "board",
                 "AGENT_CWD": "cwd", "AGENT_HOME": "agenthome"}
        env = {f"NOKO_RESEARCH_{key}": str(self.root / value) for key, value in names.items()}
        env.update(NOKO_RESEARCH_MAINBOT="7", NOKO_RESEARCH_WRITE="1", NOKO_RESEARCH_LIBRARY="lib",
                   NOKO_RESEARCH_NOTEBOOK="nb", NOKO_RESEARCH_AGENT=str(self.agent))
        env.update(HOME=str(self.root / "home"), XDG_CONFIG_HOME=str(self.root / "xdg"),
                   TMPDIR=str(self.root / "tmp"), PATH="/usr/bin:/bin")
        return env

    def script(self, rule):
        (self.root / "agenthome" / "script.json").write_text(json.dumps({"default": rule}))

    def answer(self, text, cited=(), drone=False):
        body = {"answer_markdown": text, "cited_doc_keys": list(cited),
                "needs_research_drone": drone, "research_plan": "plan" if drone else ""}
        self.script({"action": "reply", "text": json.dumps(body)})

    def launches(self):
        log = self.root / "agenthome" / "launches.log"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def run(self, *args, env=None, binary=NOKO, cut=None, stdin=None):
        variables = self.variables() if env is None else env
        if cut:
            variables = dict(variables, RESEARCH_TEST_CUT=cut)
            binary = CUT_NOKO
        return subprocess.run([str(binary), *args], env=variables, cwd=self.root / "home",
                              input=stdin, capture_output=True, text=True, timeout=180)

    def ok(self, *args, **kw):
        result = self.run(*args, **kw)
        require(result.returncode == 0, f"{args}: exit {result.returncode} {result.stderr}")
        return result

    def refused(self, message, *args, code=1, **kw):
        result = self.run(*args, **kw)
        require(result.returncode == code, f"{args}: exit {result.returncode}, want {code}: {result.stderr}")
        require(result.stdout == "", f"{args}: payload on refusal {result.stdout!r}")
        require(message in result.stderr, f"{args}: want {message!r}, got {result.stderr!r}")
        return result

    def seed(self, command, *args):
        result = subprocess.run([str(SEED), command, str(self.root), *args], capture_output=True, text=True,
                                env={"PATH": "/usr/bin:/bin", "HOME": str(self.root / "home")}, timeout=60)
        require(result.returncode == 0, f"seed {command}: {result.stderr}")
        return result.stdout

    def rows(self):
        """Domain rows only. Receipts are deliberately excluded."""
        path = self.root / "store" / "research.db"
        if not path.exists():
            return {}
        db = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
        try:
            tables = ("threads", "turns", "archive_intents", "promote_intents", "links", "close_hooks")
            return {t: sorted(db.execute(f"SELECT * FROM {t}").fetchall()) for t in tables}
        finally:
            db.close()

    def receipts(self):
        """Every stored request receipt, all columns."""
        db = sqlite3.connect(f"file:{self.root / 'store' / 'research.db'}?mode=ro", uri=True)
        try:
            return db.execute("SELECT * FROM requests ORDER BY rowid").fetchall()
        finally:
            db.close()

    def keeps_no_secret(self, marker):
        """Neither a receipt nor a turn holds the marker."""
        for row in self.receipts() + self.rows()["turns"]:
            require(not any(isinstance(value, bytes) and marker.encode() in value for value in row),
                    f"secret stored in {row}")

    def domain(self):
        return (self.rows(), (self.root / "board" / "board.img").read_bytes(), self.seed("notes"))

    def ask(self, *args):
        return json.loads(self.ok(*args, "--output", "json").stdout)

    def show(self, ref):
        return json.loads(self.ok("research", "show", ref, "--output", "json").stdout)


def grammar():
    env = Env("grammar", seed=False)
    for args, message in (
        ([], "missing research argument"), (["ask"], "missing research argument"),
        (["--help"], "missing research argument"), (["q", "x"], "invalid argument: x"),
        (["q", "--topic=a"], "invalid flag: --topic=a"), (["show", "r", "--thread", "r"], "invalid flag: --thread"),
        (["close", "r", "--output", "json"], "invalid flag: --output"),
        (["q", "--topic", "a", "--topic", "a"], "invalid flag: --topic"),
        (["q", "--topic", "--thread"], "missing value for --topic"),
        (["promote", "r"], "promote requires --title"), (["q", "--output", "yaml"], "invalid output format"),
    ):
        env.refused(message, "research", *args, code=2, env={})
    require(not list((env.root / "store").iterdir()), "usage error created a file")
    # No PATH entry can resolve a provider for the fallback route.
    near = env.run("researc", "--help", env={"PATH": "/nonexistent", "HOME": str(env.root / "home")})
    require("research host binding" not in near.stderr, "near match reached research")


def binding():
    env = Env("binding")
    base = env.variables()
    link = env.root / "link"
    link.symlink_to(env.root / "store")
    loose = env.root / "loose"
    loose.mkdir(mode=0o755)
    loose.chmod(0o755)
    names = [k for k in base if k.startswith("NOKO_RESEARCH_")]
    probes = [{k: v for k, v in base.items() if k != name} for name in names]
    probes += [dict(base, **{name: ""}) for name in names]
    for bad in ("relative", str(link), str(loose), base["NOKO_RESEARCH_TOPICS"]):
        probes.append(dict(base, NOKO_RESEARCH_STORE=bad))
    probes += [dict(base, NOKO_RESEARCH_MAINBOT=v) for v in ("0", "07", "x", "18446744073709551616")]
    probes.append(dict(base, NOKO_RESEARCH_WRITE="yes"))
    for probe in probes:
        env.refused("research host binding unavailable", "research", "question", env=probe)
    require(not list((env.root / "store").iterdir()), "binding refusal created a file")
    require(env.launches() == [], "binding refusal started the agent")
    missing = "01900000-0000-7000-8000-000000000000"
    env.refused("research thread not found", "research", "show", missing)
    env.refused("invalid ThreadRef", "research", "show", "nope")
    env.refused("research thread not found", "research", "close", missing)
    require(not list((env.root / "store").iterdir()), "read refusal created a database")


def conversation():
    env = Env("conversation")
    first = env.ok("research", "evidence")
    require(first.stdout == EVIDENCE + "\n" and first.stderr.startswith("Thread: "), f"text streams {first}")
    ref = first.stderr.split()[1]
    launch = env.launches()[-1]
    require("fake-claude-default" in launch["argv"], f"model missing {launch['argv']}")
    require(launch["env"]["HOME"] == launch["env"]["TMPDIR"] == str(env.root / "agenthome"), "agent home")
    require(launch["env"]["PATH"] == "/usr/bin:/bin", "agent path")
    require(not any(k.startswith("NOKO_") for k in launch["env"]), "host binding leaked to the agent")
    request = sent_request(launch["stdin"])
    block_negatives(launch["stdin"])
    require(request["question"] == "evidence", f"sent question {request['question']!r}")
    general = {s["doc_key"] for s in request["snippets"]}
    require(general == {"note:00000000000000000001", "item:00000000000000000002"}, f"general sources {general}")
    shown = env.show(ref)
    require(shown["thread_ref"] == ref and shown["topic"] == "topic:general", f"show {shown}")
    require(shown["status"] == "Open" and shown["closed_at"] is None and shown["created_at"].endswith("Z"), "metadata")
    require(shown["turns"] == [
        {"seq": 0, "role": "User", "text": "evidence", "cited_doc_keys": [], "drone_id": None},
        {"seq": 1, "role": "Bot", "text": EVIDENCE, "cited_doc_keys": [], "drone_id": None}], f"turns {shown}")

    # Saved wire shapes. Key order, spacing and the single newline are part of them.
    def wire(value):
        return json.dumps(value, separators=(",", ":")) + "\n"

    raw = env.ok("research", "show", ref, "--output", "json")
    saved = {"thread_ref": ref, "topic": "topic:general", "status": "Open", "created_at": shown["created_at"],
             "closed_at": None, "turns": shown["turns"]}
    require(raw.stderr == "" and raw.stdout == wire(saved), f"show bytes {raw.stdout!r}")
    require(env.ok("research", "show", ref, "--output", "jsonl").stdout == raw.stdout, "jsonl show bytes")
    for args in (("research", "show", ref), ("research", "show", ref, "--output", "text")):
        text = env.ok(*args)
        require(text.stdout == f"User: evidence\nBot: {EVIDENCE}\n" and text.stderr == "", f"show text {text}")
    asked = env.ok("research", "evidence", "--output", "json")
    other_ref = json.loads(asked.stdout)["thread_ref"]
    require(other_ref != ref and asked.stderr == "" and asked.stdout == wire(
        {"thread_ref": other_ref, "answer_markdown": EVIDENCE, "citations": [], "drone_refs": []}),
        f"ask bytes {asked.stdout!r}")

    key = "note:00000000000000000002"
    env.answer('quoted "answer"\n\ttab', [key, key])
    for spelling, output in (("ops", "json"), ("topic:ops", "jsonl")):
        result = env.ok("research", "ask", "evidence", "--topic", spelling, "--output", output)
        value = json.loads(result.stdout)
        require(result.stderr == "" and result.stdout.count("\n") == 1, "one compact object")
        require(value["citations"] == [key, key] and value["drone_refs"] == [], f"ask {value}")
        require(value["answer_markdown"] == 'quoted "answer"\n\ttab', "escaping")
    request = sent_request(env.launches()[-1]["stdin"])
    require(request["question"] == "evidence", f"sent question {request['question']!r}")
    snippets = request["snippets"]
    sources = {s["doc_key"] for s in snippets}
    require(sources == {"note:00000000000000000001", "note:00000000000000000002", "note:00000000000000000004",
                        "item:00000000000000000002", "item:00000000000000000004"}, f"ops sources {sources}")
    require(sum(len(s["text"].encode()) for s in snippets) <= 32768, "source bound")
    require(not any("foreign" in s["text"] for s in snippets), "foreign topic leaked")

    ops = value["thread_ref"]
    for args in (("research", "more evidence", "--thread", ops),
                 ("research", "ask", "more evidence", "--topic", "ops", "--thread", ops)):
        require(env.ask(*args)["thread_ref"] == ops, "continuation")
    turns = env.show(ops)["turns"]
    require([t["seq"] for t in turns] == list(range(6)), "monotone sequence")
    before, calls = env.domain(), len(env.launches())
    env.refused("thread is closed or belongs to another topic", "research", "evidence", "--thread", ops,
                "--topic", "general")
    env.refused("research topic is not available", "research", "evidence", "--topic", "absent")
    env.refused("research turn exceeds 64 KiB", "research", "e" * 65537)
    env.refused("invalid research question", "research", "")
    require(env.domain() == before and len(env.launches()) == calls, "refusal changed state or ran the agent")

    for rule, message in (
        ({"action": "exit", "code": 7}, "research agent did not complete"),
        ({"action": "garbage"}, "research agent did not complete"),
        ({"action": "reply", "text": "not json"}, "research agent returned an invalid answer"),
    ):
        env.script(rule)
        env.refused(message, "research", "evidence", "--topic", "ops")
        env.refused(message, "research", "evidence", "--thread", ops)
    for args, message in (
        (dict(text="   "), "research agent returned an invalid answer"),
        (dict(text="x", cited=["note:00000000000000000003"]), "answer cites a document outside retrieved sources"),
        (dict(text="x", drone=True), "research round limit exceeded"),
    ):
        env.answer(**args)
        env.refused(message, "research", "evidence", "--topic", "ops")
    require(env.domain() == before, "failed turns left domain data")

    env.answer("saw sk-abcdefgh12345678")
    secret = env.ask("research", "evidence sk-abcdefgh12345678")
    require("sk-abcdefgh" not in json.dumps(env.show(secret["thread_ref"])), "stored text is not redacted")
    require("sk-abcdefgh" not in env.launches()[-1]["prompt"], "prompt is not redacted")
    env.keeps_no_secret("sk-abcdefgh")
    # Two questions that redact alike are still bound differently.
    env.ask("research", "evidence sk-ijklmnop87654321")
    env.keeps_no_secret("sk-ijklmnop")
    inputs = [row[3] for row in env.receipts()[-2:]]
    require(all(value.startswith(b"sha256-v1:") and len(value) == 74 for value in inputs) and inputs[0] != inputs[1],
            f"ask inputs {inputs}")
    # A failed turn leaves a receipt without the question too.
    env.script({"action": "exit", "code": 7})
    env.refused("research agent did not complete", "research", "evidence sk-qrstuvwx12121212")
    env.keeps_no_secret("sk-qrstuvwx")
    env.answer(EVIDENCE)
    env.ok("research", "e" * 65536)

    # One pending handed over question is answered without a second User turn.
    handed = "01900000-0000-7000-8000-000000000001"
    env.seed("handoff", handed, "topic:ops", "evidence handed")
    env.ask("research", "evidence handed", "--thread", handed)
    require([t["role"] for t in env.show(handed)["turns"]] == ["User", "Bot"], "handoff duplicated")
    env.ask("research", "evidence handed", "--thread", handed)
    require(len(env.show(handed)["turns"]) == 4, "answered question is new work")

    # Owner isolation.
    other = dict(env.variables(), NOKO_RESEARCH_MAINBOT="8")
    for args in (("show", ops), ("close", ops), ("evidence", "--thread", ops), ("promote", ops, "--title", "T")):
        env.refused("research thread not found", "research", *args, env=other)
    env.refused("research topic is not available", "research", "evidence", env=other)

    # The Failed overlay keeps history and refuses turns.
    env.seed("fail", handed)
    env.refused("thread is closed or belongs to another topic", "research", "evidence", "--thread", handed)
    env.ok("research", "close", handed)
    require(env.show(handed)["status"] == "Failed", "overlay lost")

    # Another connection holds the research database. Nothing succeeds or changes.
    before, calls = env.domain(), len(env.launches())
    lock = sqlite3.connect(env.root / "store" / "research.db", isolation_level=None)
    try:
        lock.execute("BEGIN EXCLUSIVE")
        env.refused("research store is busy", "research", "show", ops)
        env.refused("research store is busy", "research", "close", ops)
        env.refused("research store is busy", "research", "promote", ops, "--title", "T")
        env.refused("research store failed", "research", "evidence", "--topic", "ops")
    finally:
        lock.close()
    require(env.domain() == before and len(env.launches()) == calls, "busy store changed state or ran the agent")
    env.ok("research", "show", ops)

    # A closed stdout is a failure.
    reader, writer = os.pipe()
    os.close(reader)
    broken = subprocess.run([str(NOKO), "research", "show", ops], env=env.variables(), stdout=writer,
                            stderr=subprocess.PIPE, timeout=60)
    os.close(writer)
    require(broken.returncode == 1, f"broken pipe exit {broken.returncode}")


def interrupted():
    env = Env("interrupted")
    env.script({"action": "stall", "key": "stall"})
    child = subprocess.Popen([str(NOKO), "research", "evidence sk-abcdefgh12345678"], env=env.variables(), cwd=env.root / "home",
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        deadline = time.monotonic() + 30
        while not (env.root / "agenthome" / "launch-stall").exists():
            require(child.poll() is None and time.monotonic() < deadline, "agent did not start")
            time.sleep(0.02)
        child.send_signal(signal.SIGINT)
        out, err = child.communicate(timeout=60)
    finally:
        if child.poll() is None:
            child.kill()
            child.wait()
    require(child.returncode == 1 and out == "", f"interruption {child.returncode} {out!r} {err!r}")
    require(env.rows()["threads"] == [], "interrupted turn left a thread")
    require(len(env.receipts()) == 1, "interrupted turn left no receipt")
    env.keeps_no_secret("sk-abcdefgh")


def archive_and_promote():
    env = Env("promote")
    ref = env.ask("research", "evidence", "--topic", "ops")["thread_ref"]
    calls = len(env.launches())
    bare = env.ask("research", "evidence", "--topic", "bare")["thread_ref"]
    calls += 1
    before = env.domain()
    env.refused("topic has no board item", "research", "promote", bare, "--title", "T")
    env.refused("invalid title", "research", "promote", ref, "--title", "   ")
    require(env.domain() == before, "refused promotion had an effect")

    image = env.root / "board" / "board.img"
    saved = image.read_bytes()
    image.write_bytes(b"not a board")
    env.refused("research promotion failed", "research", "promote", ref, "--title", "Follow up evidence")
    require(image.read_bytes() == b"not a board", "refused promotion rewrote the damaged board")
    image.write_bytes(saved)
    require(env.domain() == before, "damaged board promotion had an effect")

    unrelated = env.seed("card", "ops", "Follow up evidence").strip()
    task = env.ok("research", "promote", ref, "--title", "Follow up evidence").stdout.strip()
    require(task.isdigit() and task != unrelated, f"same title adopted {task}")
    shown = env.run("work", "show", "--store", str(env.root / "board"), "--topic", "topic:ops", "--json", task)
    require(shown.returncode == 0, f"board readback {shown}")

    def detail(item):
        got = env.ok("work", "show", "--store", str(env.root / "board"), "--topic", "topic:ops", "--json", item)
        return json.loads(got.stdout)["view"]

    card = detail(task)
    require(card["row"]["id"] == task and card["row"]["title"] == "Follow up evidence", f"card {card}")
    require(card["row"]["kind"] == "task" and card["row"]["status"].lower() == "backlog", f"card lane {card}")

    def primary(view):
        return [p["parent"] for p in view["placements"] if p["primary"]]

    # The card sits under the same topic anchor as the unrelated card.
    require(len(primary(card)) == 1 and primary(card) == primary(detail(unrelated)), f"card parent {card}")
    note, linked, key, text, topic = env.seed("link", ref, "Follow up evidence").rstrip("\n").split("\t")
    require(linked == task and key == f"research-promote:{ref}:{task}", "hand-back key")
    require(text == f"[board:{task}] Follow up evidence" and topic == "topic:ops", "hand-back text")
    require(f"{note}\tresearch\tchat-log\ttopic:ops" in env.seed("notes"), "archive note")
    require(env.show(ref)["status"] == "Open", "promotion changed status")
    env.refused("thread is closed or belongs to another topic", "research", "evidence", "--thread", ref)
    env.seed("retitle", task, "Edited")
    before = env.domain()
    require(env.ok("research", "promote", ref, "--title", "Follow up evidence").stdout.strip() == task, "repeat")
    require(env.domain() == before, "repeat had an effect")

    closed = env.ok("research", "close", ref).stdout.strip()
    require(closed == note, "close reuses the archive")
    first = env.show(ref)
    require(first["status"] == "Closed" and len(first["turns"]) == 2 and first["closed_at"].endswith("Z"), "closed")
    require(env.ok("research", "close", ref).stdout.strip() == note, "repeat close")
    require(env.show(ref) == first and len(env.rows()["close_hooks"]) == 1, "repeat changed time or hook")
    env.refused("thread is closed or belongs to another topic", "research", "evidence", "--thread", ref)
    notes = env.seed("notes")
    require(ref in notes and "User: evidence" in notes and f"Bot: {EVIDENCE}" in notes, "transcript")
    require(len(env.launches()) == calls, "show, close or promote ran the agent")


def corrupt_history():
    """A history that does not validate is refused before any receipt, also where
    a recorded link or a missing anchor would otherwise decide the command."""
    env = Env("corrupt-history")

    def thread(topic):
        return env.ask("research", "evidence", "--topic", topic)["thread_ref"]

    def damage(ref):
        db = sqlite3.connect(env.root / "store" / "research.db")
        try:
            with db:
                changed = db.execute("UPDATE turns SET drone=x'78' WHERE owner=7 AND thread=? AND role=0", (ref.encode(),))
                require(changed.rowcount == 1, "one User turn to damage")
        finally:
            db.close()

    def refused(*args):
        before, receipts = env.domain(), env.receipts()
        env.refused("research store is corrupt", *args)
        require(env.domain() == before, f"{args}: a corrupt history had an effect")
        require(env.receipts() == receipts, f"{args}: a corrupt history left a receipt")

    linked, unarchived, bare = thread("ops"), thread("ops"), thread("bare")
    env.ok("research", "promote", linked, "--title", "linked")
    for ref in (linked, unarchived, bare):
        damage(ref)
    refused("research", "promote", linked, "--title", "linked")
    refused("research", "close", unarchived)
    refused("research", "promote", unarchived, "--title", "fresh")
    refused("research", "promote", bare, "--title", "no anchor")


def oversized_history():
    """History written before appends were bounded, one byte over the knowledge
    limit: it stays readable, and close and promotion name the bound."""
    env = Env("oversized")
    env.ask("research", "evidence", "--topic", "ops")  # creates the database
    ref = "01900000-0000-7000-8000-0000000000ff"
    # A 79 byte header, then 8 and 7 bytes of framing for each User and Bot turn:
    # 79 + 127 * 131072 + 130994 = 16777217.
    texts = ["u" * 65528, "b" * 65529] * 127 + ["u" * 65528, "b" * 65451]
    require(79 + sum(map(len, texts)) + 15 * 128 == 16 * 1024 * 1024 + 1, "fixture arithmetic")
    db = sqlite3.connect(env.root / "store" / "research.db")
    try:
        with db:
            db.execute("INSERT INTO threads VALUES(7,?,?,0,0,1,0,0,0)", (ref.encode(), b"topic:ops"))
            db.executemany("INSERT INTO turns VALUES(7,?,?,?,?,x'',x'')",
                           [(ref.encode(), seq, seq % 2, text.encode()) for seq, text in enumerate(texts)])
    finally:
        db.close()
    shown = env.show(ref)["turns"]
    require([(t["seq"], t["role"], t["text"]) for t in shown]
            == [(seq, ("User", "Bot")[seq % 2], text) for seq, text in enumerate(texts)], "oversized history lost")

    # (operation number, request input, arguments)
    for op, parts, args in ((1, ("close", ref), ("close", ref)),
                            (2, ("promote", ref, "legacy"), ("promote", ref, "--title", "legacy"))):
        before, receipts = env.domain(), env.receipts()
        env.refused("research thread is full", "research", *args)
        require(env.domain() == before, f"{args}: a refused note had an effect")
        after = env.receipts()
        require(after[:len(receipts)] == receipts and len(after) == len(receipts) + 1, f"{args}: receipts")
        _, owner, operation, given, state, *_ = after[-1]
        require((owner, operation, given, state) == (7, op, "\0".join(parts).encode(), 3),
                f"{args}: not this request's Failed receipt")


def moved_and_removed():
    env = Env("moved")

    def thread():
        return env.ask("research", "evidence", "--topic", "ops")["thread_ref"]

    def cut(point, *args):
        result = env.run(*args, cut=point)
        require(result.returncode == 70 and result.stdout == "", f"cut {point}: {result}")

    # A retry that names another publication directory is refused.
    ref = thread()
    cut("after_archive_intent", "research", "close", ref)
    empty = env.root / "other-knowledge"
    empty.mkdir(mode=0o700)
    before = env.domain()
    env.refused("research host binding unavailable", "research", "close", ref,
                env=dict(env.variables(), NOKO_RESEARCH_KNOWLEDGE=str(empty)))
    require(env.domain() == before and not list(empty.iterdir()), "moved knowledge retry had an effect")
    env.ok("research", "close", ref)

    other = Env("moved-board")
    ref = thread()
    cut("after_promote_intent", "research", "promote", ref, "--title", "moved")
    before, foreign = env.domain(), (other.root / "board" / "board.img").read_bytes()
    env.refused("research host binding unavailable", "research", "promote", ref, "--title", "moved",
                env=dict(env.variables(), NOKO_RESEARCH_BOARD=str(other.root / "board")))
    require(env.domain() == before, "moved board retry had an effect")
    require((other.root / "board" / "board.img").read_bytes() == foreign, "another board was written")
    env.ok("research", "promote", ref, "--title", "moved")
    shutil.rmtree(other.root)  # created by this case

    # A tombstone under the intended note ID is an unknown outcome.
    ref = thread()
    cut("after_archive_intent", "research", "close", ref)
    env.seed("tomb", str(env.rows()["archive_intents"][0][2]))
    before = env.domain()
    for _ in range(2):
        env.refused("research archive outcome is indeterminate", "research", "close", ref)
    env.refused("thread is closed or belongs to another topic", "research", "evidence", "--thread", ref)
    require(env.domain() == before and env.show(ref)["status"] == "Open", "tombstoned archive had an effect")


def cuts():
    env = Env("cuts")

    def thread():
        return env.ask("research", "evidence", "--topic", "ops")["thread_ref"]

    def cut(point, *args):
        result = env.run(*args, cut=point)
        require(result.returncode == 70 and result.stdout == "", f"cut {point}: {result}")

    cut("before_ask_commit", "research", "evidence", "--topic", "ops")
    require(env.rows()["threads"] == [], "cut before commit left a thread")

    def chat_notes():
        return env.seed("notes").count("# Research conversation")

    for point in ("after_archive_intent", "after_archive_publish"):
        ref, count = thread(), chat_notes()
        cut(point, "research", "close", ref)
        env.refused("thread is closed or belongs to another topic", "research", "evidence", "--thread", ref)
        env.ok("research", "close", ref)
        require(chat_notes() == count + 1, f"{point} duplicated the archive")

    # Another writer takes the intended note ID, so a new ID is chosen.
    ref = thread()
    cut("after_archive_intent", "research", "close", ref)
    taken = str(env.rows()["archive_intents"][0][2])
    env.seed("note", taken, "# other writer")
    require(env.ok("research", "close", ref).stdout.strip() != taken, "foreign note adopted")

    def cards(title):
        return env.run("work", "list", "--store", str(env.root / "board"), "--topic", "topic:ops", "--json").stdout.count(title)

    for point, title in (("after_promote_intent", "cut intent"), ("after_board_apply", "cut applied"),
                         ("after_promote_commit", "cut recorded")):
        ref = thread()
        cut(point, "research", "promote", ref, "--title", title)
        task = env.ok("research", "promote", ref, "--title", title).stdout.strip()
        require(cards(title) == 1, f"{point} duplicated the card")
        require(env.ok("research", "promote", ref, "--title", title).stdout.strip() == task, "repeat")

    ref = thread()
    cut("after_promote_intent", "research", "promote", ref, "--title", "raced")
    taken = env.seed("card", "ops", "competitor").strip()
    require(env.ok("research", "promote", ref, "--title", "raced").stdout.strip() != taken, "competitor adopted")

    ref = thread()
    cut("after_board_apply", "research", "promote", ref, "--title", "edited")
    planned = str(env.rows()["promote_intents"][0][8])
    env.seed("retitle", planned, "changed by another writer")
    before = env.domain()
    env.refused("research promotion outcome is indeterminate", "research", "promote", ref, "--title", "edited")
    require(env.domain() == before, "indeterminate recovery had an effect")


def during_turn():
    """Change state while the agent turn is open, then let the turn publish."""
    env = Env("during-turn")
    ref = env.ask("research", "evidence", "--topic", "ops")["thread_ref"]

    def held(key, meanwhile, *args):
        env.script({"action": "gate", "key": key, "text": json.dumps(
            {"answer_markdown": "late", "cited_doc_keys": [], "needs_research_drone": False, "research_plan": ""})})
        child = subprocess.Popen([str(NOKO), *args], env=env.variables(), cwd=env.root / "home",
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 30
            while not (env.root / "agenthome" / f"launch-{key}").exists():
                require(child.poll() is None and time.monotonic() < deadline, f"{key}: agent did not start")
                time.sleep(0.02)
            env.answer(EVIDENCE)
            expected = meanwhile()
            (env.root / "agenthome" / f"release-{key}").write_text("")
            out, err = child.communicate(timeout=60)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
        return child.returncode, out, err, expected

    def lost(key, message, meanwhile, *args):
        code, out, err, expected = held(key, meanwhile, *args)
        require(code == 1 and out == "" and message in err, f"{key}: {code} {out!r} {err!r}")
        require(env.domain() == expected, f"{key}: the refused turn changed domain data")

    def requests(sql):
        db = sqlite3.connect(env.root / "store" / "research.db")
        try:
            with db:
                return db.execute(sql).rowcount
        finally:
            db.close()

    def stale_writer():
        env.ask("research", "evidence again", "--thread", ref)
        return env.domain()

    lost("stale", "thread is closed or belongs to another topic", stale_writer,
         "research", "evidence", "--thread", ref)
    require([t["seq"] for t in env.show(ref)["turns"]] == list(range(4)), "stale writer appended")

    # The topic policy is read again at publication.
    aside = env.root / "topics-aside"
    aside.mkdir(mode=0o700)

    def revoke():
        for entry in list((env.root / "topics").iterdir()):
            entry.rename(aside / entry.name)
        return env.domain()

    lost("revoked", "research topic is not available", revoke, "research", "evidence", "--thread", ref)
    for entry in list(aside.iterdir()):
        os.replace(entry, env.root / "topics" / entry.name)

    # A receipt that vanished cannot become success and rolls the turn back.
    def vanish():
        require(requests("DELETE FROM requests WHERE state=1") == 1, "one pending request")
        return env.domain()

    lost("vanished", "thread is closed or belongs to another topic", vanish, "research", "evidence", "--thread", ref)

    # A receipt for another input is reported as failure and commits nothing.
    def mismatch():
        require(requests("UPDATE requests SET input=x'00' WHERE state=1") == 1, "one pending request")
        return env.domain()

    lost("mismatch", "research request failed", mismatch, "research", "evidence", "--thread", ref)

    # Close wins over a turn that is still running.
    def close():
        env.ok("research", "close", ref)
        return env.domain()

    lost("closed", "thread is closed or belongs to another topic", close, "research", "evidence", "--thread", ref)


def handback_is_recorded():
    """A successful promotion always has its own recorded link and hand-back,
    even when another bound board hands out the same task number."""
    env, other = Env("handback"), Env("handback-board")
    ref = env.ask("research", "evidence", "--topic", "ops")["thread_ref"]
    first = env.ok("research", "promote", ref, "--title", "first").stdout
    second = env.run("research", "promote", ref, "--title", "second",
                     env=dict(env.variables(), NOKO_RESEARCH_BOARD=str(other.root / "board")))
    links = len(env.rows()["links"])
    if second.returncode == 0:
        require(links == 2, f"success without a recorded hand-back: tasks {first!r} {second.stdout!r}, links {links}")
    else:
        require(second.returncode == 1 and second.stdout == "" and links == 1, f"refused promotion {second}")



def conversation_page_reopen(witness=None):
    env = Env("conversation-page")
    first = env.ask("research", "list")["thread_ref"]
    second = env.ask("research", "evidence", "--topic", "ops")["thread_ref"]
    env.ask("research", "continue", "--thread", first)
    env.ok("research", "close", second)
    path = env.root / "store" / "research.db"
    foreign = b"00000000-0000-7000-8000-000000000001"
    with closing(sqlite3.connect(path)) as db, db:
        db.execute("UPDATE threads SET created_ms=123")
        for key in (foreign, first.encode()):
            db.execute("INSERT INTO threads VALUES(8,?,?,0,0,123,0,0,77)", (key, b"topic:foreign"))
    with closing(sqlite3.connect(f"file:{path}?mode=ro", uri=True)) as db:
        rows = db.execute("SELECT id,topic,status,failed,revision FROM threads WHERE owner=7 ORDER BY id").fetchall()
    expected = [{"thread_ref": key.decode(), "topic": topic.decode(),
                 "status": "Failed" if failed else "Closed" if state else "Open", "revision": revision}
                for key, topic, state, failed, revision in rows]
    variables = {k: v for k, v in env.variables().items()
                 if k in ("HOME", "XDG_CONFIG_HOME", "TMPDIR", "PATH", "NOKO_RESEARCH_STORE",
                          "NOKO_RESEARCH_MAINBOT")}
    variables.update(TMP=variables["TMPDIR"], TEMP=variables["TMPDIR"])
    (env.root / "home" / ".noko" / "nokoapp" / "models.conf").unlink()

    def snapshot():
        files = {str(p.relative_to(env.root)): p.read_bytes() if p.is_file() else None
                 for p in env.root.rglob("*")}
        return env.rows(), env.receipts(), env.launches(), files

    before = snapshot()

    def page(*args, phase="first", read_env=variables):
        result = env.run("research", "--list", *args, env=read_env)
        require(result.returncode == 0, f"clean page {phase} exit {result.returncode}: {result.stderr}")
        value = json.loads(result.stdout)
        require(result.stderr == "" and set(value) == {"threads", "next_cursor"}
                and result.stdout == json.dumps(value, separators=(",", ":")) + "\n",
                f"page wire shape {result}")
        return result.stdout, value

    raw, one = page("--limit", "1")
    require(one["threads"] == expected[:1], "clean page first rows diverged")
    token = one["next_cursor"]
    require(isinstance(token, str) and len(token) == 103, "first page continuation")
    if witness == "first":
        return
    _, two = page("--cursor", token, "--limit", "1", "--output", "json", phase="second")
    require(two == {"threads": expected[1:], "next_cursor": None}, "clean page second rows diverged")
    if witness == "second":
        return
    require(page("--limit", "1")[0] == raw, "reopened page bytes changed")
    require(page("--limit", "100")[1] == {"threads": expected, "next_cursor": None}, "maximum page")
    for row in expected:
        shown = json.loads(env.ok("research", "show", row["thread_ref"], "--output", "json", env=variables).stdout)
        require(all(shown[k] == row[k] for k in ("thread_ref", "topic", "status")), "page does not match Show")
    empty = dict(variables, NOKO_RESEARCH_MAINBOT="9")
    require(json.loads(env.ok("research", "--list", env=empty).stdout) ==
            {"threads": [], "next_cursor": None}, "empty owner")
    restart = "research page changed; restart listing"
    env.refused(restart, "research", "--list", "--limit", "2", "--cursor", token, env=variables)
    env.refused(restart, "research", "--list", "--limit", "1", "--cursor", token,
                env=dict(variables, NOKO_RESEARCH_MAINBOT="8"))
    changed = token[:-1] + ("0" if token[-1] != "0" else "1")
    env.refused(restart, "research", "--list", "--limit", "1", "--cursor", changed, env=variables)
    refused = env.refused("invalid research page cursor", "research", "--list", "--cursor", "secret-token",
                          code=2, env=variables)
    require("secret-token" not in refused.stderr, "cursor echoed on refusal")
    read, write = os.pipe()
    os.close(read)
    try:
        lost = subprocess.run([str(NOKO), "research", "--list"], env=variables, cwd=env.root / "home",
                              stdout=write, stderr=subprocess.PIPE, text=True, timeout=180)
        require(lost.returncode == 1 and "research page output failed" in lost.stderr, "lost page output")
    finally:
        os.close(write)
    require(snapshot() == before, "page reads changed files, requests or launches")

    copy = env.root / "copied-store"
    copy.mkdir(mode=0o700)
    copy_path = copy / path.name
    shutil.copyfile(path, copy_path)
    copy_path.chmod(0o600)
    copied_env = dict(variables, NOKO_RESEARCH_STORE=str(copy))
    before = snapshot()
    env.refused(restart, "research", "--list", "--limit", "1", "--cursor", token, env=copied_env)
    copied_token = page("--limit", "1", read_env=copied_env)[1]["next_cursor"]
    require(snapshot() == before, "copied-store reads had effects")

    with closing(sqlite3.connect(path)) as db, db:
        db.execute("UPDATE threads SET revision=revision+1 WHERE owner=7 AND id=?",
                   (expected[1]["thread_ref"].encode(),))
    before = snapshot()
    env.refused(restart, "research", "--list", "--limit", "1", "--cursor", token, env=variables)
    require(snapshot() == before, "revision refusal had effects")

    with closing(sqlite3.connect(copy_path)) as db, db:
        db.execute("INSERT INTO threads VALUES(7,?,?,0,0,123,0,0,0)", (foreign, b"topic:general"))
    before = snapshot()
    env.refused(restart, "research", "--list", "--limit", "1", "--cursor", copied_token, env=copied_env)
    require(snapshot() == before, "insertion refusal had effects")


if __name__ == "__main__":
    import run_turns

    sys.path.insert(0, str(ROOT / "tests"))
    from knowledge_handover.consumer import scoped_handover_sink

    os.umask(0o077)
    run_cases = {
        "cited_run_turn": lambda env: run_turns.cited_run_turn(env, require, sent_request),
        "tool_run_turn": lambda env: run_turns.tool_run_turn(env, require, sent_request),
        "run_turn_denials": lambda env: run_turns.run_turn_denials(env, require, sent_request),
        "run_input_limits": lambda env: run_turns.run_input_limits(env, require, sent_request),
        "conversation_cancel_late_reply": lambda env: run_turns.conversation_cancel_late_reply(env, require),
        "conversation_remove_receipt": lambda env: run_turns.conversation_remove_receipt(env, require),
    }
    if len(sys.argv) == 6 and sys.argv[5] == "scoped_handover_sink":
        scoped_handover_sink(Env, require, CUT_NOKO)
        print("case scoped_handover_sink passed", flush=True)
        sys.exit(0)
    if len(sys.argv) == 6 and sys.argv[5] in run_cases:
        name = sys.argv[5]
        run_cases[name](Env(name))
        print("case", name, "passed", flush=True)
        sys.exit(0)
    if len(sys.argv) > 5:
        require(sys.argv[5:] in (["first"], ["second"]), "unknown page witness")
        conversation_page_reopen(sys.argv[5])
        print("conversation page witness passed", flush=True)
        sys.exit(0)
    for case in (conversation_page_reopen, grammar, binding, conversation, interrupted, archive_and_promote, corrupt_history,
                 oversized_history, moved_and_removed, cuts, during_turn, handback_is_recorded):
        case()
        print("case", case.__name__, "passed", flush=True)
    for name, case in run_cases.items():
        if name == "tool_run_turn":
            continue
        case(Env(name))
        print("case", name, "passed", flush=True)
    scoped_handover_sink(Env, require, CUT_NOKO)
    print("case scoped_handover_sink passed", flush=True)
    print("research acceptance passed")
