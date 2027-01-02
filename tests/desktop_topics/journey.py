"""Offline Topics disclosure journey using independently built binaries.

The driver runs the real screen, feed, shell input and offscreen painter.
Only the separate probe process injects faults. All processes are owned and
reaped here. Clocked schedules use the existing private fixture listener.
"""

from contextlib import closing, contextmanager
import fcntl
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import select
import shutil
import sqlite3
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests"))
sys.path.insert(0, str(ROOT / "tests/app_topics"))
from schedules.check import Box, agent_workflow, private, require, wait_until
from topic_jobs.check import World, serve
from topic_memory.check import doc
from app_topics.check import fixture, held_agent, running_row
import services_agent

APP = ".noko/nokoapp"
BOT = 1
SIDE = "topic:side"
NEIGHBOR = "topic:neighbor"
PAGE = 4
MESSAGE = "disclosure-fixture-message-private"
ANSWER = "answer-of-claude"
RAW_TOKEN = "sk-abcdefgh123456"
MEMORY = "retained-note [REDACTED]"
NEIGHBOR_MEMORY = "Only the neighbor memory has this row"
# The detail view wraps ASCII after 32 columns. Keep both pieces exact.
NEIGHBOR_LINES = (NEIGHBOR_MEMORY[:32], NEIGHBOR_MEMORY[32:])
UNAVAILABLE = "Detail unavailable. Select the topic or agent task again."
BUSY = "The detail store is busy. Select again to retry."
RECEIPT, HISTORY, SUGGEST, MEMORY_TAB, NEXT, BACK, LOOK_HISTORY, LOOK_SUGGEST = range(32, 40)


def key(text):
    value = 0xcbf29ce484222325
    for b in text.encode():
        value = ((value ^ b) * 1099511628211) & ((1 << 64) - 1)
    return value & ((1 << 56) - 1) or 1


def evidence(root, name, **record):
    with (root / "evidence.jsonl").open("a", encoding="utf-8") as out:
        out.write(json.dumps({"step": name, **record}, ensure_ascii=False) + "\n")


def complete(root, name, process, argv, stdout, stderr):
    evidence(root, name, argv=argv, exit=process.returncode,
             stdout=str(stdout.resolve()), stderr=str(stderr.resolve()))


def public_argv(argv):
    result = list(map(str, argv))
    hide = {"--catalog-token", "--digest", "--cursor"}
    for i in range(1, len(result)):
        if result[i-1] in hide or (i == 2 and result[1] == "send"):
            result[i] = "<omitted>"
    return result


class FixtureBox(Box):
    def __init__(self, scratch, noko):
        self.logs = private(scratch / "cli")
        self.sequence = 0
        super().__init__(scratch, noko)

    def run(self, *args):
        return self.logged(*args)

    def logged(self, *args, data=b"", binary=None):
        cmd = [str(binary or self.binary), *map(str, args)]
        self.sequence += 1
        name = f"cli-{self.sequence:03}"
        stdout = self.logs / f"{name}.out"
        stderr = self.logs / f"{name}.err"
        with stdout.open("wb") as out, stderr.open("wb") as err:
            with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=out, stderr=err,
                                  env=self.env, cwd=self.cwd) as done:
                try:
                    done.communicate(data, timeout=50)
                except subprocess.TimeoutExpired:
                    done.kill()
                    done.communicate(timeout=10)
                    raise
                finally:
                    complete(self.logs.parent, name, done, public_argv(cmd), stdout, stderr)
        return subprocess.CompletedProcess(cmd, done.returncode, stdout.read_bytes(), stderr.read_bytes())


class TopicWorld(World):
    def __init__(self, scratch, noko, clock):
        self.box = FixtureBox(scratch, noko)
        self.driver = clock
        self.topics = private(self.box.home / APP / "topics")
        self.policy, self.generation = 1, 1
        self.workflow = "topics-disclosure-fixture"
        graph = agent_workflow(self.workflow, ["task", "memoryRevision", "memoryVersion", "firedAt"])
        graph["nodes"][1]["agentSandbox"] = "read-only"
        self.box.register(graph, "--param", "task=fixture", "--param", "memoryRevision=0",
                          "--param", "memoryVersion=0", "--param", "firedAt=fixture")
        self.grant = [*self.box.grant, "--max-agent-sandbox", "read-only"]
        for i, topic in enumerate((SIDE, NEIGHBOR)):
            self.policy_edit("create", 0, topic, "--title", topic.removeprefix("topic:").title(), "--order", i)
        self.box.command("board", "create", "--topic", "side", "--title", "Side board fixture")
        self.box.command("board", "create", "--topic", "neighbor", "--title", "Neighbor board fixture")

    def call(self, *args, data=b"", status=0, binary=None):
        end = time.monotonic() + 8
        while True:
            result = self.box.logged(*args, data=data, binary=binary)
            busy = b"topic_job_busy" in result.stderr or b"topic store is locked" in result.stderr
            if status != 0 or not busy or result.returncode == 0 or time.monotonic() >= end:
                break
            time.sleep(0.03)
        acceptable = status if isinstance(status, tuple) else (status,)
        require(result.returncode in acceptable, public_argv(result.args), result.returncode, result.stderr[-800:])
        if result.returncode:
            require(not result.stdout, "refusal emitted data")
        return result.stdout

    def policy_edit(self, action, expected, topic=SIDE, *tail):
        result = self.call("topic", action, "--store", self.topics, "--bot", BOT, "--topic", topic,
                           "--profile", "local", "--target", "local", "--write",
                           "--operation", "noko.topic." + action, "--expected", expected, *tail)
        return json.loads(result)["topic"]["revision"]

    def scope(self, kind="upkeep", policy=None, topic=SIDE, bot=BOT, path=None, service=False):
        return ["--topic-jobs" if service else "--topics", path or self.topics,
                "--bot", bot, "--topic", topic, "--revision", policy or self.policy, "--job", kind]

    def memory(self, action, *, topic=SIDE, data=b"", edit=None):
        tail = []
        if edit is not None:
            revision, head, request = edit
            tail = ["--profile", "local", "--target", "local", "--write", "--operation",
                    "noko.memory.topic." + action, "--expected", revision, "--head", head, "--request", request]
        return json.loads(self.call("memory", "topic", action, "--topics", self.topics, "--bot", BOT,
                                    "--topic", topic, "--revision", self.policy if topic == SIDE else 1,
                                    *tail, data=data))

    def drone(self, drone_id):
        result = self.call("drone", "status", drone_id, "--output", "json")
        return json.loads(result)


def set_up(world):
    notes = [(f"entry-{i:02}", f"Note number {i}") for i in range(25)]
    world.memory("edit", edit=(0, 0, 1), data=doc(notes=[("retained", f"retained-note {RAW_TOKEN}"), *notes],
                                                history=[("last", "Last retained history entry")]))
    world.memory("edit", edit=(1, 1, 2), data=doc(notes=[("superseded", "Undo this content")]))
    world.memory("undo", edit=(2, 2, 3))
    world.memory("edit", topic=NEIGHBOR, edit=(0, 0, 1),
                 data=doc(notes=[("neighbor", "Only the neighbor memory has this row")]))
    show = world.memory("show")
    require((show["revision"], show["head"]) == (3, 1) and MEMORY in show["document"] and
            RAW_TOKEN not in show["document"] and "Undo this content" not in show["document"], "undo/redact CLI")
    boundary = world.bind()
    look_boundary = world.bind(kind="look-around")
    upkeep = [world.jobs("run", request=i)["id"] for i in (11, 12)]
    look = world.jobs("run", kind="look-around", request=13)["id"]
    with serve(world, boundary - 9, rights="history,fire") as server:
        finished = world.finished(2)
        require({row["occurrence"] for row in finished} == set(upkeep), "unexpected completed upkeep occurrence")
        require(server.process.poll() is None, "the upkeep clock ended before shutdown")
    evidence(world.box.logs.parent, "upkeep-clock", exit=server.process.returncode, log=str(server.log.resolve()),
             argv=[str(world.driver), "events", "serve", *map(str, world.scope(service=True)),
                   "--generation", str(world.generation), "--job-rights", "history,fire", "<fixture launch grant>"])
    with serve(world, look_boundary - 9, rights="history,fire", kind="look-around") as server:
        wait_until("settled look-around", lambda: any(row["stage"] == "Finished" and row["occurrence"] == look
                   for row in world.jobs("history", "--limit", 100, kind="look-around")["items"]), seconds=20)
        require(server.process.poll() is None, "the look-around clock ended before shutdown")
    evidence(world.box.logs.parent, "look-around-clock", exit=server.process.returncode, log=str(server.log.resolve()),
             argv=[str(world.driver), "events", "serve", *map(str, world.scope(service=True, kind="look-around")),
                   "--generation", str(world.generation), "--job-rights", "history,fire", "<fixture launch grant>"])
    for i, occurrence in enumerate(upkeep, start=21):
        world.jobs("feedback", "--occurrence", occurrence, "--rating", "too-frequent", request=i)
    world.jobs("feedback", "--occurrence", look, "--rating", "too-frequent", kind="look-around", request=31)
    first = world.jobs("history", "--limit", 1)
    require(first["cursor"], "the CLI fixture has no cursor")
    world.jobs("history", "--cursor", first["cursor"], kind="look-around", status=(1, 2))
    world.jobs("suggestions", "--cursor", first["cursor"], status=(1, 2))
    world.jobs("history", topic=NEIGHBOR, status=1)
    require(len(world.box.starts()) == len(world.box.receipts()) == 3, "fixture dispatch did not settle exactly three times")
    return show


class Screen:
    def __init__(self, scratch, driver, world, name, probe=False):
        self.scratch, self.name = scratch, name
        self.stdout = scratch / f"{name}.frames.jsonl"
        self.stderr = scratch / f"{name}.err"
        self.argv = [str(driver), str(world.box.base), "probe" if probe else "journey"]
        self.control = b""
        with self.stderr.open("wb") as err:
            self.process = subprocess.Popen(self.argv, env=world.box.env, cwd=world.box.cwd,
                                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err)
        self.frame = None

    def read(self):
        end = time.monotonic() + 25
        while b"\n" not in self.control:
            pipes, _, _ = select.select([self.process.stdout], [], [], max(0, end - time.monotonic()))
            require(pipes, "incomplete offscreen response", self.name, self.stderr)
            got = os.read(self.process.stdout.fileno(), 65536)
            require(got, "offscreen controller ended early", self.name, self.stderr)
            self.control += got
            require(len(self.control) < 2_000_000, "offscreen response too large")
        line, self.control = self.control.split(b"\n", 1)
        with self.stdout.open("ab") as out:
            out.write(line + b"\n")
        return json.loads(line)

    def send(self, text):
        self.process.stdin.write((text + "\n").encode())
        self.process.stdin.flush()

    def command(self, text="frame"):
        self.send(text)
        self.frame = self.read()
        if "labels" in self.frame:
            require(not any(secret in label for label in self.frame["labels"]
                            for secret in (MESSAGE, ANSWER, RAW_TOKEN)), "private payload in the frame", self.name)
        return self.frame

    def until(self, predicate, what, seconds=14):
        deadline = time.monotonic() + seconds
        while True:
            state = self.command()
            if predicate(state):
                return state
            require(time.monotonic() < deadline, what, state, self.stderr)
            time.sleep(0.08)

    def wait(self, label):
        return self.until(lambda f: label in f["labels"], f"label missing: {label}")

    def wait_profile(self, name, revision):
        return self.until(lambda f: (f["profile_name"], f["profile_revision"]) == (name, revision),
                          f"Topics did not present profile {name} at catalog revision {revision}")

    def target(self, kind, identity=None):
        targets = self.frame["targets"]
        matched = [t for t in targets if t["kind"] == kind and (identity is None or t["key"] == identity)]
        require(len(matched) == 1, "expected one hit target", kind, identity, matched)
        return matched[0]

    def choose(self, kind, identity=None):
        t = self.target(kind, identity)
        return self.command(f"click {t['x']} {t['y']}")

    def menu_topics(self):
        self.frame = self.read()
        require(self.frame["active"] == 0, "the journey did not start at the menu")
        self.choose(240, 1)
        self.wait("Upkeep history")
        return self.topic(SIDE)

    def topic(self, topic):
        return self.choose(1, key(topic))

    def finish(self, failed):
        try:
            if self.process.poll() is None:
                try:
                    self.send("quit")
                except BrokenPipeError:
                    if not failed:
                        raise
            if not failed:
                require(self.read() == {"joined": True}, "missing successful supervisor join")
            rest, _ = self.process.communicate(timeout=10)
            if rest or self.control:
                with self.stdout.open("ab") as out:
                    out.write(self.control + rest)
                require(failed, "trailing offscreen output")
        finally:
            if self.process.poll() is None:
                self.process.kill()
                tail, _ = self.process.communicate(timeout=10)
                with self.stdout.open("ab") as out:
                    out.write(self.control + tail)
            complete(self.scratch, self.name, self.process, self.argv, self.stdout, self.stderr)
        if not failed:
            require(self.process.returncode == 0, "offscreen exit", self.name, self.process.returncode, self.stderr)


@contextmanager
def screen(root, driver, world, name, probe=False):
    session = Screen(root, driver, world, name, probe)
    failed = True
    try:
        session.menu_topics()
        yield session
        failed = False
    finally:
        session.finish(failed)


def labels(frame, *expected):
    require(set(expected) <= set(frame["labels"]), "missing projected fields", expected, frame["labels"])


def cleared(frame, *private, pending=False):
    forbidden = (NEXT,) if pending else (NEXT, BACK)
    require(not any(t["kind"] in forbidden for t in frame["targets"]), "stale detail hit target")
    require(not any(any(word in label for word in private) for label in frame["labels"]),
            "stale labels", private, frame["labels"])


def receipt(session, drone, cli):
    record = cli["record"]
    state = record["state"]
    expected_state = state + " (unfinished)" if state in ("Queued", "Starting", "Running") else state
    drone_label = f"Drone  {drone}"

    def selected_receipt(frame):
        shown = frame["labels"]
        return drone_label in shown and any(
            title == "Agent task receipt" and heading == expected_state
            for title, heading in zip(shown, shown[1:])
        )

    frame = session.until(selected_receipt, f"receipt missing for {drone} in state {expected_state}")
    labels(frame, f"Topic  {record['topic']}", drone_label, "Placement  local",
           "Cancel requested" if record["cancel_requested"] else "Cancel not requested",
           f"Answer  {record['answer_bytes']} of {record['answer_total_bytes']} bytes")
    if cli["latest_progress"] is not None:
        stats = cli["latest_progress"]
        labels(frame, f"Elapsed  {stats['elapsed_ms']} ms", f"Events  {stats['events']}")
    return frame


def history_rows(session, world, kind, tab, *, hold_first_next=False):
    session.choose(tab, key(SIDE))
    cursor, pages = None, 0
    references = set()
    while True:
        page = world.jobs("history", "--limit", PAGE, *("--cursor", cursor) if cursor else (), kind=kind)
        rows = page["items"]
        require(rows, "history fixture has an empty page", kind)
        first = f"Sequence {rows[0]['sequence']}, occurrence {rows[0]['occurrence']}"
        frame = session.wait(first)
        seen = set(frame["labels"])
        # Scroll the actual detail rows to include a page with terminal fields.
        for _ in range(6):
            scrolled = session.command("scroll -300")
            seen.update(scrolled["labels"])
        expected_heads = {f"Sequence {row['sequence']}, occurrence {row['occurrence']}" for row in rows}
        require({label for label in seen if label.startswith("Sequence ")} == expected_heads,
                "history contained another subject or page", kind, seen)
        expected_receipts = {f"Event receipt  {row['receipt']}" for row in rows if row["receipt"]}
        require({label for label in seen if label.startswith("Event receipt  ")} == expected_receipts,
                "history displayed a different set of event references", kind, expected_receipts, sorted(seen))
        for row in rows:
            expected = [f"Sequence {row['sequence']}, occurrence {row['occurrence']}",
                        f"Scheduled {row['scheduledAt']}, fired {row['firedAt']} (Unix seconds)",
                        f"{row['stage']}, outcome {row['outcome']}, attempt {row['attempt']}"]
            if row["receipt"]:
                require(re.fullmatch(r"evt-[0-9a-f]{32}", row["receipt"]), "unexpected event receipt format")
                expected.append(f"Event receipt  {row['receipt']}")
                references.add(row["receipt"])
            if row["run"]:
                expected.append(f"Run  {row['run']}")
            if row.get("publication") == "unknown":
                expected.append("Publication unknown")
            if row.get("terminal") == "unconfirmed":
                expected.append("Terminal result unconfirmed")
            require(set(expected) <= seen, "history page differs from CLI", kind, expected, sorted(seen))
        cursor = page["cursor"]
        pages += 1
        if cursor is None:
            require(all(t["kind"] != NEXT for t in session.frame["targets"]), "last page offers Next")
            published = {row["receipt_id"] for row in world.box.receipts()}
            require(len(references) == (2 if kind == "upkeep" else 1) and references <= published,
                    "history references differ from the durable event receipts", kind, references)
            return pages
        require(pages < 10, "native cursor did not reach the end")
        if hold_first_next and pages == 1:
            # Keep a reread of the current page in flight while Next replaces it.
            session.command("hold")
            session.command("held")
            cleared(session.choose(NEXT), "Sequence ", "Event receipt  ", pending=True)
            session.command("release")
        else:
            session.choose(NEXT)


def suggestions(session, world, kind, tab):
    session.choose(tab, key(SIDE))
    rows = world.jobs("suggestions", "--limit", PAGE, kind=kind)["items"]
    require(rows, "test fixture has no pending suggestions", kind)
    expected_heads = {f"Suggestion {row['suggestion']}, feedback {row['feedback']}, occurrence {row['occurrence']}"
                      for row in rows}
    for row in rows:
        heading = f"Suggestion {row['suggestion']}, feedback {row['feedback']}, occurrence {row['occurrence']}"
        frame = session.wait(heading)
        # A page can contain several suggestions. Match every field to its
        # own heading, including the three lines of its digest.
        lines = frame["labels"]
        require(lines.count(heading) == 1, "ambiguous suggestion heading", heading)
        first = lines.index(heading) + 1
        last = next((i for i in range(first, len(lines)) if lines[i].startswith("Suggestion ")), len(lines))
        detail = lines[first:last]
        labels({"labels": detail}, f"Workflow  {row['workflow']}",
               f"Queue (cap {row['beforeCap']}) → Skip (cap {row['afterCap']})",
               f"Base {row['base']}, policy {row['revision']}, generation {row['generation']}")
        starts = [i for i, line in enumerate(detail) if line.startswith("Digest  ")]
        require(len(starts) == 1, "missing or ambiguous digest", heading)
        digest_rows = detail[starts[0]:starts[0]+3]
        require("".join(digest_rows).removeprefix("Digest  ") == row["digest"], "wrong digest", digest_rows)
    require({label for label in session.frame["labels"] if label.startswith("Suggestion ")} == expected_heads,
            "suggestions contained another subject or page", kind)
    return rows


def durable(world):
    home = world.box.home / APP
    roots = [home / "topics", home / "drones", home / "tasks", world.box.events, world.box.record]
    result = {}
    for root in roots:
        for path in sorted(root.rglob("*")):
            if path.is_file():
                result[str(path.relative_to(world.box.base))] = sha256(path.read_bytes()).hexdigest()
    return result


def no_write(root, world, phase, before):
    after = durable(world)
    evidence(root, phase, dispatches=len(world.box.starts()), receipts=len(world.box.receipts()),
             before=before, after=after)
    require(after == before, "disclosure changed durable files", phase)


def live_receipt(root, driver, world):
    box = world.box
    exe = fixture(box)
    stdout, stderr = root / "send.out", root / "send.err"
    argv = [box.binary, "send", MESSAGE, "--authorize-launch", "--agent", "claude-code", "--executable", exe,
            "--home", box.base / "agent-home", "--model", services_agent.MODEL, "--topic", "side"]
    with stdout.open("wb") as out, stderr.open("wb") as err:
        sender = subprocess.Popen(list(map(str, argv)), cwd=box.base / "work", env=box.env,
                                  stdin=subprocess.DEVNULL, stdout=out, stderr=err)
    try:
        with held_agent(exe, sender) as owned:
            drone = wait_until("live drone", lambda: running_row(world.call("drone", "list").decode()), seconds=15)
            owned.ready = True
            with screen(root, driver, world, "live-then-settled") as session:
                session.until(lambda f: any(t["kind"] == 3 and t["key"] == key(drone) for t in f["targets"]),
                              "working agent was not a selectable row")
                session.choose(3, key(drone))
                running = receipt(session, drone, world.drone(drone))
                require(any(t["kind"] == 5 for t in running["targets"]), "Cancel task was not preserved")
                Path(f"{exe}.release").touch(mode=0o600)
                require(sender.wait(timeout=15) == 0, "the held sender did not settle")
                receipt(session, drone, world.drone(drone))
                session.command("refresh")
                cleared(session.frame, f"Drone  {drone}", "Placement  local")
    finally:
        complete(root, "send", sender, public_argv(argv), stdout, stderr)
    evidence(root, "live-to-settled", drone=drone, topic=SIDE, fixture_launches=1)
    return drone


def normal(root, driver, world, drone, memory_show):
    before = durable(world)
    with screen(root, driver, world, "bot_access_refresh") as session:
        session.choose(3, key(drone))
        receipt(session, drone, world.drone(drone))
        require(history_rows(session, world, "upkeep", HISTORY) >= 2, "upkeep did not page")
        require(history_rows(session, world, "look-around", LOOK_HISTORY) >= 2, "look-around did not page")
        pending = suggestions(session, world, "upkeep", SUGGEST)
        suggestions(session, world, "look-around", LOOK_SUGGEST)
        session.choose(MEMORY_TAB, key(SIDE))
        frame = session.wait(MEMORY)
        labels(frame, f"Revision {memory_show['revision']}, version {memory_show['head']}",
               "Instructions", "Preferences", "Notes")
        require(NEIGHBOR_MEMORY not in frame["labels"] and NEIGHBOR_LINES[0] not in frame["labels"],
                "memory crossed topic")
        for _ in range(7):
            session.command("scroll -450")
        labels(session.frame, "History", "Last retained history entry")
        session.topic(NEIGHBOR)
        cleared(session.frame, MEMORY, "Last retained history entry")
        session.choose(MEMORY_TAB, key(NEIGHBOR))
        frame = session.wait(NEIGHBOR_LINES[0])
        start = frame["labels"].index(NEIGHBOR_LINES[0])
        require(frame["labels"][start - 1:start + 2] == ["neighbor", *NEIGHBOR_LINES],
                "neighbor memory lost or changed wrapped text")
        session.command("close")
        cleared(session.frame, NEIGHBOR_MEMORY, NEIGHBOR_LINES[0])
        session.command("open")
        cleared(session.frame, NEIGHBOR_MEMORY, NEIGHBOR_LINES[0])
        no_write(root, world, "normal-no-writes", before)
        session.topic(SIDE)
        suggestions(session, world, "upkeep", SUGGEST)
        decision = pending[0]
        dismissed = f"Suggestion {decision['suggestion']},"
        world.jobs("dismiss", "--suggestion", decision["suggestion"], "--digest", decision["digest"], request=32)
        session.until(lambda f: not any(label.startswith(dismissed) for label in f["labels"]),
                      "dismissed suggestion survived a scheduled read")
        session.command("refresh")
        cleared(session.frame, dismissed)
        remaining = suggestions(session, world, "upkeep", SUGGEST)
        require(decision["suggestion"] not in {row["suggestion"] for row in remaining},
                "refresh restored the dismissed suggestion")
    before = durable(world)
    with screen(root, driver, world, "fresh-process-reopen") as session:
        session.choose(SUGGEST, key(SIDE))
        remaining = world.jobs("suggestions")["items"]
        require(decision["suggestion"] not in {row["suggestion"] for row in remaining},
                "dismissed suggestion still in CLI")
        if remaining:
            row = remaining[0]
            session.wait(f"Suggestion {row['suggestion']}, feedback {row['feedback']}, occurrence {row['occurrence']}")
        else:
            session.wait("No pending suggestions on this page.")
        require(not any(label.startswith(f"Suggestion {decision['suggestion']},") for label in session.frame["labels"]),
                "dismissed suggestion still in frame")
        # Back returns to the list; reopening always needs a fresh selection.
        if any(t["kind"] == BACK for t in session.frame["targets"]):
            session.choose(BACK)
        session.choose(3, key(drone))
        receipt(session, drone, world.drone(drone))
    no_write(root, world, "reopen-no-writes", before)


def hold_selection(session, tab, subject):
    frame = session.command("hold")
    require(not any(t["kind"] == BACK for t in frame["targets"]), "hold requires a fresh detail selection")
    labels(session.choose(tab, key(subject)), "Reading detail…")
    session.target(BACK)
    session.command("held")


def profile_restore(session):
    # A live profile switch fences the held request even when the next profile
    # reaches the same HOME store. Switching back cannot restore old pixels.
    hold_selection(session, MEMORY_TAB, SIDE)
    prior = session.frame["profile_revision"]
    other = session.command("profile other")["profile_change"]
    require(other > prior, "profile switch did not advance the catalog")
    session.command("release")
    cleared(session.wait(UNAVAILABLE), MEMORY)
    cleared(session.wait_profile("other", other), MEMORY)

    restored = session.command("profile default")["profile_change"]
    require(restored > other, "switching back did not advance the catalog")
    session.command("refresh")
    frame = session.wait_profile("default", restored)
    labels(frame, "Upkeep history")
    cleared(frame, MEMORY)
    # Recovery requires a new click against the exact restored profile frame.
    session.choose(MEMORY_TAB, key(SIDE))
    session.wait(MEMORY)
    cleared(session.choose(BACK), MEMORY)


def move_drone_topic(database, drone, old_topic, new_topic):
    with closing(sqlite3.connect(database)) as db, db:
        require(db.execute("UPDATE drones SET topic=? WHERE id=? AND topic=?",
                           (new_topic, drone, old_topic)).rowcount == 1,
                "failed to move the fixture drone between topics", old_topic, new_topic)


def probes(root, driver, world, drone):
    before = durable(world)
    with screen(root, driver, world, "fault-probes", probe=True) as session:
        session.command("deny")
        session.choose(MEMORY_TAB, key(SIDE))
        cleared(session.wait(UNAVAILABLE), MEMORY)
        session.command("allow")

        # The old A request is blocked outside the policy lock. New A has a
        # different generation and ticket even though subject and tab match.
        hold_selection(session, MEMORY_TAB, SIDE)
        hidden = session.command("pixels")
        cleared(hidden, MEMORY, pending=True)
        session.topic(NEIGHBOR)
        session.choose(MEMORY_TAB, key(NEIGHBOR))
        session.topic(SIDE)
        session.choose(MEMORY_TAB, key(SIDE))
        later = session.command("pixels")
        require(later["pixels"] == hidden["pixels"], "a pending response painted detail pixels")
        session.command("release")
        session.wait(MEMORY)

        session.command("refresh")
        hold_selection(session, HISTORY, SIDE)
        before_queue = session.frame["acted"]
        session.command("fill")
        session.choose(MEMORY_TAB, key(SIDE))
        cleared(session.wait("Too many requests are waiting. Try again."), MEMORY, "Sequence ")
        session.command("release")
        session.until(lambda f: f["acted"] >= before_queue + 16, "the refused queue did not drain")

        session.choose(MEMORY_TAB, key(SIDE))
        session.wait(MEMORY)
        painted = session.command("pixels")
        session.command("fail 0")
        failed = session.until(lambda f: f["failures"] > painted["failures"], "draft failure was not observed")
        cleared(failed, MEMORY)
        require(session.command("pixels")["pixels"] != painted["pixels"], "failed read left old pixels")
        session.command("refresh")
        cleared(session.wait("Upkeep history"), MEMORY)
        session.choose(MEMORY_TAB, key(SIDE))
        session.wait(MEMORY)
        session.command("fail-row")
        cleared(session.wait(UNAVAILABLE), MEMORY, "Last retained history entry")

        session.choose(HISTORY, key(SIDE))
        session.until(lambda f: any(t["kind"] == NEXT for t in f["targets"]), "expected a cursor")
        lock_path = world.topics / "topic-jobs" / "lock"
        with lock_path.open("rb") as lock:
            def acquire():
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    return True
                except BlockingIOError:
                    return False
            wait_until("private job image lock", acquire, seconds=6)
            cleared(session.wait(BUSY), "Sequence ")
        cleared(session.command(), "Sequence ")
        require(history_rows(session, world, "upkeep", HISTORY, hold_first_next=True) >= 2,
                "history did not recover and advance after explicit selection")
    no_write(root, world, "injection-no-writes", before)

    image = world.topics / "topic-jobs" / "image"
    original = image.read_bytes()
    with screen(root, driver, world, "authority-probes", probe=True) as session:
        try:
            hold_selection(session, HISTORY, SIDE)
            damaged = bytearray(original)
            damaged[len(damaged) // 2] ^= 1
            image.write_bytes(damaged)
            session.command("release")
            cleared(session.wait(UNAVAILABLE), "Sequence ")
            require(image.read_bytes() == damaged, "read repaired the damaged job image")
        finally:
            image.write_bytes(original)

        rows = world.jobs("history", "--limit", PAGE)["items"]
        require(rows, "restored job image has no CLI history")
        first = rows[0]
        session.choose(HISTORY, key(SIDE))
        session.wait(f"Sequence {first['sequence']}, occurrence {first['occurrence']}")
        cleared(session.choose(BACK), "Sequence ")
        require(image.read_bytes() == original, "read modified the restored job image")

        profile_restore(session)

        # Real CLI pause while an old response is held before policy admission.
        hold_selection(session, MEMORY_TAB, SIDE)
        world.policy = world.policy_edit("pause", world.policy)
        session.command("release")
        cleared(session.wait(UNAVAILABLE), MEMORY)
        session.command("close")
        cleared(session.command("open"), MEMORY)
        paused = session.wait("Resume topic")
        require(not any(t["kind"] == MEMORY_TAB for t in paused["targets"]),
                "a paused topic offered a new memory read")
        world.policy = world.policy_edit("resume", world.policy)
        session.command("refresh")
        session.wait("Upkeep history")
        session.choose(MEMORY_TAB, key(SIDE))
        session.wait(MEMORY)
        session.choose(BACK)

        # Deliberate wrong-topic fault, at the same root and exact drone ID.
        drones = world.box.home / APP / "drones"
        database = drones / "drones.db"
        hold_selection(session, 3, drone)
        move_drone_topic(database, drone, SIDE, NEIGHBOR)
        try:
            session.command("release")
            cleared(session.wait(UNAVAILABLE), f"Drone  {drone}", "Placement  local")
        finally:
            move_drone_topic(database, drone, NEIGHBOR, SIDE)
        session.command("refresh")
        session.until(lambda f: any(t["kind"] == 3 and t["key"] == key(drone) for t in f["targets"]),
                      "restored drone row was not observed")
        session.choose(3, key(drone))
        receipt(session, drone, world.drone(drone))
        cleared(session.choose(BACK), f"Drone  {drone}", "Placement  local")
        hold_selection(session, 3, drone)
        moved = drones.with_name("drones-displaced")
        drones.rename(moved)
        shutil.copytree(moved, drones)
        session.command("release")
        cleared(session.wait(UNAVAILABLE), f"Drone  {drone}", "Placement  local")
        require(sha256((moved / "drones.db").read_bytes()).digest() ==
                sha256((drones / "drones.db").read_bytes()).digest(), "replaced database was written by a read")
        session.command("close")
        cleared(session.command("open"), f"Drone  {drone}", "Placement  local")

    world.jobs("revoke", request=45)
    before = durable(world)
    with screen(root, driver, world, "fresh-after-probes") as session:
        require(history_rows(session, world, "upkeep", HISTORY) >= 2, "fire revoke erased the local owner's history")
        session.choose(BACK)
        session.choose(3, key(drone))
        receipt(session, drone, world.drone(drone))
    no_write(root, world, "fresh-after-probes-no-writes", before)


def main():
    if len(sys.argv) != 6:
        raise SystemExit("usage: journey.py NOKO TOPIC_JOB_CLOCK_DRIVER OFFSCREEN_DRIVER PRIVATE_DIR REVISION")
    noko, clock, driver = [Path(a).resolve(strict=True) for a in sys.argv[1:4]]
    root = Path(sys.argv[4]).resolve(strict=True)
    revision = sys.argv[5]
    require(root.is_dir() and not list(root.iterdir()) and root.stat().st_uid == os.geteuid()
            and root.stat().st_mode & 0o077 == 0, "need a new private fixture directory")
    require(re.fullmatch("[0-9a-f]{40}", revision), "expected the checked Git revision")
    evidence(root, "start", revision=revision, fixture="bot_access_refresh", argv=public_argv(sys.argv))
    for path in (noko, clock, driver):
        evidence(root, "binary", path=str(path), sha256=sha256(path.read_bytes()).hexdigest())
    world = None
    failed = None
    try:
        world = TopicWorld(root, noko, clock)
        memory = set_up(world)
        drone = live_receipt(root, driver, world)
        normal(root, driver, world, drone, memory)
        probes(root, driver, world, drone)
    except BaseException as exc:
        failed = exc
        raise
    finally:
        if world is not None:
            services_agent.close(world.box.record, failed)
    evidence(root, "completed", revision=revision, dispatches=len(world.box.starts()),
             receipts=len(world.box.receipts()), result="passed")
    print(root / "evidence.jsonl", flush=True)


if __name__ == "__main__":
    main()
