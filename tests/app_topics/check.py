"""Gate for the Topics screen (docs/migration/noko-app-topics.md, section 10).

usage: check.py run <driver> <noko-app> <noko> <dir>

Expected values are written by hand from the design. Every HOME is new and lies
below <dir>. No window is shown, noko-app is never started without an argument,
and the only agent is the offline fixture of tests/delegate_agents, so no login
or network is used.
"""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
# Before this folder, so that "check" is the app shell's.
sys.path.insert(0, str(ROOT / "tests/app_shell"))

from check import Box, PROCESS_LIMIT, equal, private, require  # noqa: E402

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
            require(all(abs(a - b) <= 1 for a, b in zip(s["canvas"], [0x14, 0x0f, 0x0c, 0xff])), what + " canvas")
        else:
            require(all(abs(a - b) <= 1 for a, b in zip(s["sidebar"], [0xff] * 4)), what + " sidebar")
            require(all(abs(a - b) <= 1 for a, b in zip(s["canvas"], [0xf9, 0xf6, 0xf4, 0xff])), what + " canvas")
        # Output counts, not work counts.
        # The topic list is 720 points high: 720 / 44 = 16.4, so 17 rows meet
        # it. The lines are 664 high: 664 / 32 = 20.75, so 21 lines meet it, one
        # of which is the header.
        equal(s["topic_targets"], 17, what + " topic targets")
        equal(s["task_targets"], 20, what + " task targets")
        equal(s["bar_ink"], 0, what + " ink below the lists")
    hundred, again = shots[2], shots[3]
    equal((hundred["commands"], hundred["labels"]), (again["commands"], again["labels"]),
          "100 and 4096 tasks emit the same")


def fixture(box):
    """The offline agent of tests/delegate_agents, held until it ends itself."""
    folder = private(box.base / "bin")
    exe = folder / "claude"
    interpreter = sys.executable
    head = f"#!{interpreter}" if len(interpreter) < 100 and " " not in interpreter else \
        f'#!/bin/sh\n"exec" "{interpreter}" "$0" "$@"'
    fake = (ROOT / "tests/delegate_agents/fake.py").read_text(encoding="utf-8")
    exe.write_text(f"{head}\n{fake}", encoding="utf-8")
    exe.chmod(0o700)
    Path(f"{exe}.cfg").write_text(json.dumps({"scenario": "stall", "models": []}))
    return exe


def kill_agents(exe):
    """The fixture runs in its own process group."""
    record = Path(f"{exe}.obs")
    if not record.exists():
        return
    for line in record.read_text().splitlines():
        if not line.endswith("}"):
            continue
        group = json.loads(line).get("pgid")
        if group:
            try:
                os.killpg(group, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass


def header(title, n):
    return {"header": title, "n": n}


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
        try:
            deadline = time.monotonic() + 25  # the fixture ends itself after 40 seconds
            while True:
                listed = box.run(noko, "drone", "list").stdout.decode()
                if " Running topic:side" in listed:
                    break
                require(held.poll() is None and time.monotonic() < deadline,
                        f"the held agent never showed running: {listed!r}")
                time.sleep(0.05)
            drone = listed.split()[0]
            before = board.read_bytes()
            got = box.driver(driver, "topics")
            held.wait(PROCESS_LIMIT)
        finally:
            if held.poll() is None:
                held.kill()
                held.wait()
            kill_agents(exe)

    tasks = [header("To do", 1), {"task": "Write the guide"}, header("Done", 1), {"task": "Ship it"}]
    want = [{"topic": "topic:side", "open": 1, "working": 1}, header("Agents working", 1),
            {"agent": "claude-code", "state": "Running"}, *tasks,
            {"code": 1},  # Requested
            {"topic": "topic:side", "open": 1, "working": 0}, *tasks, header("Finished agent tasks", 1),
            {"agent": "claude-code", "state": "Cancelled"},
            {"code": 0},  # Done
            {"paused": True}]
    equal(got, want, "the driver")
    status = json.loads(box.run(noko, "drone", "status", drone, "--output", "json", code=None).stdout)
    equal(status["record"]["state"], "Cancelled", "noko drone status")
    shown = box.run(noko, "topic", "show", "--store", str(box.home / APP / "topics"), "--bot", "1",
                    "--topic", "topic:side").stdout.decode()
    require("lifecycle=paused" in shown, f"noko topic show: {shown!r}")
    require(board.read_bytes() == before, "the task board changed")


def empty(driver, directory):
    box = Box(directory, "empty")
    equal(box.driver(driver, "empty"), [{"topics": 0, "agents": 0, "problems": 0}], "an empty HOME")
    equal(list(box.home.iterdir()), [], "HOME after looking")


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
    }
    with ThreadPoolExecutor(3) as pool:
        futures = {name: pool.submit(part) for name, part in parts.items()}
        failed = {name: f.exception() for name, f in futures.items() if f.exception() is not None}
    for name, error in failed.items():
        print(f"--- {name}: {type(error).__name__}: {error}", flush=True)
    require(not failed, f"failed parts: {sorted(failed)}")
    print(f"app topics: {', '.join(parts)} ok", flush=True)


def main():
    mode, *args = sys.argv[1:]
    {"run": run}[mode](*args)


if __name__ == "__main__":
    main()
