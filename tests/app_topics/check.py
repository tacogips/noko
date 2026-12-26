"""Gate for the Topics screen (docs/migration/noko-app-topics.md, section 10).

usage: check.py run <driver> <noko-app> <noko> <dir>

Expected values are written by hand from the design. Every HOME is new and lies
below <dir>. No window is shown, noko-app is never started without an argument,
and the only agent is the offline fixture of tests/delegate_agents, so no login
or network is used.
"""
import json
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
# Before this folder, so that "check" is the app shell's.
sys.path.insert(0, str(ROOT / "tests/app_shell"))

from check import Box, PROCESS_LIMIT, close_to, equal, private, require, run_parts  # noqa: E402
import harness  # noqa: E402
from cleanup import held_agent  # noqa: E402
from held import strict_object  # noqa: E402

APP = ".noko/nokoapp"


def pixels(driver, directory):
    shots = Box(directory, "pixels").driver(driver, "pixels")
    equal([(s["shot"], s["scale"]) for s in shots],
          [("light", 1), ("light", 2), ("hundred", 1), ("again", 1), ("dark", 1)], "shots")
    for s in shots:
        what = f"{s['shot']} at scale {s['scale']}"
        equal((s["width"], s["height"]), (1380 * s["scale"], 840 * s["scale"]), what + " size")
        # BGRA.
        if s["shot"] == "dark":
            close_to(s["canvas"], [0x14, 0x0f, 0x0c, 0xff], what + " canvas")
        else:
            close_to(s["sidebar"], [0xff] * 4, what + " sidebar")
            close_to(s["canvas"], [0xf9, 0xf6, 0xf4, 0xff], what + " canvas")
        # Output counts, not work counts.
        # The topic list is 720 points high: 720 / 44 = 16.4, so 17 rows meet
        # it. The lines are 664 high: 664 / 32 = 20.75, so 21 lines meet it, one
        # of which is the header.
        equal(s["topic_targets"], 17, what + " topic targets")
        equal(s["task_targets"], 20, what + " task targets")
        rows = s["topic_targets"] + s["task_targets"]
        harness.require_drawn(s, what, rows, rows)
        equal(s["bar_ink"], 0, what + " ink below the lists")
    hundred, again = shots[2], shots[3]
    # Equal costs say nothing unless the two captures drew different inputs.
    equal(tuple((s.get("held_topics"), s.get("held_tasks")) for s in (hundred, again)), ((100, 100), (256, 4096)),
          "the topics and tasks held at capture")
    equal((hundred["commands"], hundred["labels"]), (again["commands"], again["labels"]),
          "100 and 4096 tasks emit the same")


def fixture(box):
    """The offline agent of tests/delegate_agents, held at its gate until the
    cancel, its release file or its own time limit ends it."""
    folder = private(box.base / "bin")
    exe = folder / "claude"
    interpreter = sys.executable
    head = f"#!{interpreter}" if len(interpreter) < 100 and " " not in interpreter else \
        f'#!/bin/sh\n"exec" "{interpreter}" "$0" "$@"'
    fake = (ROOT / "tests/delegate_agents/fake.py").read_text(encoding="utf-8")
    exe.write_text(f"{head}\n{fake}", encoding="utf-8")
    exe.chmod(0o700)
    Path(f"{exe}.cfg").write_text(json.dumps({"scenario": "gate", "models": []}))
    return exe


def header(title, n):
    return {"header": title, "n": n}


def running_row(listed):
    """The id of the one row of `drone list` (id, state, topic) that runs in the
    side topic, or None while there is none."""
    rows = [line.split() for line in listed.splitlines()]
    found = [row[0] for row in rows if row[1:] == ["Running", "topic:side"]]
    require(len(found) <= 1, f"more than one running agent: {listed!r}")
    return found[0] if found else None


def require_cancelled(drone, sender_code, log, status):
    """The command that sent drone ended because it was cancelled, said so in its
    one end line, of that drone, and `drone status` answers for the same one."""
    equal(sender_code, 1, "the sender's exit")
    require(log.endswith(b"\n"), f"the sender's output ends in a cut line: {log[-200:]!r}")
    ends = [m.groups() for line in log.split(b"\n") if (m := re.fullmatch(rb"drone (\S+) ended: (.*)", line))]
    require(len(ends) == 1 and ends[0][0] == drone.encode() and re.fullmatch(rb"Cancelled(?:: .*)?", ends[0][1]),
            f"the sender's end lines: {ends}")
    equal(status.returncode, 0, "noko drone status")
    record = strict_object(status.stdout)["record"]
    equal((record["id"], record["state"]), (drone, "Cancelled"), "noko drone status")


# The keys of one text row, in the order odin/topiccli/render.odin writes them.
# Only a typed row has a kind, before the title.
ROW_KEYS = ("bot", "id", "lifecycle", "pinned", "index", "revision", "deadline", "delegatable_tags",
            "allow_delegate_nodes", "preferred_workflows", "title")


def require_paused(shown):
    """What `noko topic show` printed for the side topic of bot 1: one complete
    tab-separated row in UTF-8 that says it is paused. A field ends at its first
    "=", so a title cannot stand for another field."""
    try:
        text = shown.decode("utf-8")
    except UnicodeDecodeError as error:
        raise AssertionError(f"noko topic show: not UTF-8: {error}") from error
    require(text.endswith("\n") and text.count("\n") == 1 and "\r" not in text,
            f"noko topic show: not one row: {shown!r}")
    fields = [field.partition("=") for field in text[:-1].split("\t")]
    keys = tuple(key for key, _, _ in fields)
    typed = (*ROW_KEYS[:-1], "kind", ROW_KEYS[-1])
    require(all(mark for _, mark, _ in fields) and keys in (ROW_KEYS, typed),
            f"noko topic show: not the fields of a row: {shown!r}")
    row = {key: value for key, _, value in fields}
    equal((row["bot"], row["id"], row["lifecycle"]), ("1", "topic:side", "paused"), "noko topic show")


def topics(driver, noko, directory):
    box = Box(directory, "topics")
    box.run(noko, "topic", "create", "side")
    for title, status in (("Write the guide", "todo"), ("Ship it", "done")):
        box.run(noko, "board", "create", "--topic", "side", "--title", title, "--status", status)

    work, agent_home = private(box.base / "work"), private(box.base / "agent-home")
    exe = fixture(box)
    board = box.home / APP / "tasks" / "tasks.sqlite"
    with open(box.base / "held.log", "wb") as log:
        held = subprocess.Popen(
            [str(noko), "send", "say it", "--authorize-launch", "--agent", "claude-code", "--executable", str(exe),
             "--home", str(agent_home), "--model", "fixture-model", "--topic", "side"],
            env=box.env(), cwd=work, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        with held_agent(exe, held) as run:
            deadline = time.monotonic() + 25  # the fixture ends itself after 40 seconds
            while True:
                listed = box.run(noko, "drone", "list").stdout.decode()
                drone = running_row(listed)
                if drone is not None:
                    break
                require(held.poll() is None and time.monotonic() < deadline,
                        f"the held agent never showed running: {listed!r}")
                time.sleep(0.05)
            run.ready = True
            before = board.read_bytes()
            got = box.driver(driver, "topics")
            held.wait(PROCESS_LIMIT)

    tasks = [header("To do", 1), {"task": "Write the guide"}, header("Done", 1), {"task": "Ship it"}]
    want = [{"topic": "topic:side", "open": 1, "working": 1}, header("Agents working", 1),
            {"agent": "claude-code", "state": "Running"}, *tasks,
            {"code": 1},  # Requested
            {"topic": "topic:side", "open": 1, "working": 0}, *tasks, header("Finished agent tasks", 1),
            {"agent": "claude-code", "state": "Cancelled"},
            {"code": 0},  # Done
            {"paused": True}]
    equal(got, want, "the driver")
    status = box.run(noko, "drone", "status", drone, "--output", "json", code=None)
    require_cancelled(drone, held.returncode, (box.base / "held.log").read_bytes(), status)
    shown = box.run(noko, "topic", "show", "--store", str(box.home / APP / "topics"), "--bot", "1",
                    "--topic", "topic:side").stdout
    require_paused(shown)
    require(board.read_bytes() == before, "the task board changed")


def empty(driver, directory):
    box = Box(directory, "empty")
    equal(box.driver(driver, "empty"), [{"topics": 0, "agents": 0, "problems": 0}], "an empty HOME")
    equal(list(box.home.iterdir()), [], "HOME after looking")


# What the driver's records mode prints: follow on a session with fake effects
# over synthetic snapshots, one for each take. A snapshot that is not the awaited
# one is passed over, another agent or topic gets no request, and a line that is
# not written whole stops before the request that follows it.
def steps_expected():
    def topic(working):
        return {"topic": "topic:side", "open": 1, "working": working}

    def agent(state):
        return {"agent": "claude-code", "state": state}

    todo, task = {"header": "To do", "n": 1}, {"task": 'Write "the" guide'}
    working = [topic(1), {"header": "Agents working", "n": 1}, agent("Running"), todo, task]
    ended = [topic(0), todo, task, {"header": "Finished agent tasks", "n": 1}, agent("Cancelled")]
    requested, done, paused = {"code": 1}, {"code": 0}, {"paused": True}
    cancel, pause = ("cancel", 9), ("pause", 5)

    def end(name, exit_code, *asked):
        return harness.trace(name, exit_code, asked, 10_000, True)

    # First the synthetic list: the refused last name, off the screen, publishes
    # nothing, and the whole list ends in it.
    names = [{"family": "topic", "published": False}, {"topics": 256, "last_topic": "topic:t255"}]

    return [*names,
            *working, requested, *ended, done, paused, end("emptied between takes", 0, cancel, pause),
            *working, requested, *ended, end("another agent ended", 1, cancel),
            # A take with no snapshot expires the one before: nothing of it is printed.
            *working, requested, end("another agent ended, then none", 1, cancel),
            # What the last take returned is printed when the awaited one never comes.
            *working, end("working on another topic", 1),
            end("on another topic, then none", 1),
            *working, end("working index past the end", 1),
            *working, end("already cancelling", 1),
            end("nothing", 1),
            end("first line cut", 1),
            *working[:4], end("line before cancel unended", 1),
            *working, end("code unended", 1, cancel),
            *working, requested, *ended[:4], end("line before pause cut", 1, cancel),
            *working, requested, *ended, done, end("last record unended", 1, cancel, pause),
            *working, requested, *ended, done, paused, end("short writes", 0, cancel, pause)]


def records(driver, directory):
    equal(Box(directory, "records").driver(driver, "records"), steps_expected(),
          "steps under replaced snapshots and refused output")


def entry(app, directory):
    box = Box(directory, "entry")
    r = box.run(app, "--help")
    equal((r.stdout, r.stderr), (b"usage: noko-app [--help]\n", b""), "--help")
    equal(list(box.home.iterdir()), [], "HOME after --help")


def run(driver, app, noko, directory):
    driver, app, noko = (Path(p).resolve() for p in (driver, app, noko))
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    parts = {
        "pixels": lambda: pixels(driver, directory),
        "topics": lambda: topics(driver, noko, directory),
        "empty": lambda: empty(driver, directory),
        "entry": lambda: entry(app, directory),
        "records": lambda: records(driver, directory),
        "session": lambda: harness.require_sessions(
            harness.require_contained(driver, "empty", directory), [(10_000, True)]),
    }
    run_parts("app topics", parts)


def main():
    mode, *args = sys.argv[1:]
    {"run": run}[mode](*args)


if __name__ == "__main__":
    main()
