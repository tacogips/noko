"""Real `noko tui --topics`, `--topic` and `--needs-you` sessions on headless PTYs.

Usage: python -B pty_check.py NOKO WORK_DIR SEED [--only CASE | --owner-check MAIN_TEST]

WORK_DIR is private and empty, and no other user can write its ancestors. Every
HOME is new, the environment is built from nothing and the only agents are
offline fixtures. Stored records are read with sqlite3 in read-only mode, not
with Noko. No window is opened and only processes started here are signalled.
The first failure of a case prints "FAIL case X: ...".
"""
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
NOKO = str(Path(sys.argv[1]).resolve())
WORK = str(Path(sys.argv[2]).resolve())
SEED = str(Path(sys.argv[3]).resolve())
ONLY = sys.argv[5] if len(sys.argv) > 5 and sys.argv[4] == "--only" else None
OWNER_TEST = Path(sys.argv[5]).resolve() if len(sys.argv) > 5 and sys.argv[4] == "--owner-check" else None
OWNER_TEST_NAME = "main.desk_questions_leave_the_owner_to_a_local_answer"


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# The run fixtures read their arguments when loaded. The driver binary is unused.
sys.argv = [sys.argv[0], NOKO, NOKO, WORK]
cli = load("run_defaults_cli", ROOT / "tests/run_defaults/cli_check.py")
pty_terminal = load("terminal_control_pty", ROOT / "tests/terminal_control/pty_check.py")
check, tree, private = cli.check, cli.tree, cli.private

FAKE = (ROOT / "tests/delegate_agents/fake.py").read_text(encoding="utf-8")
CLAUDE_FIXTURE = (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text(encoding="utf-8")
WAIT = 120
# Delegate states as stored.
RUNNING, COMPLETED, CANCELLED = 2, 3, 6
HINTS_NEEDS = "j/k move   Enter open   r refresh   q quit"


def wait(predicate, what):
    limit = time.monotonic() + WAIT
    while True:
        value = predicate()
        if value:
            return value
        check(time.monotonic() < limit, "timed out", what)
        time.sleep(0.05)


def shows(terminal, text):
    terminal.until(lambda s: any(text in s.row(y) for y in range(s.rows)), text, WAIT)


def hides(terminal, text):
    terminal.until(lambda s: not any(text in s.row(y) for y in range(s.rows)), ("gone", text), WAIT)


def open_tui(box, *args):
    return pty_terminal.Terminal([NOKO, "tui", *map(str, args)], box.env())


def quit_cleanly(terminal, key=b"q"):
    terminal.send(key)
    terminal.finish(0, WAIT)


def confirm(terminal, prompt):
    """Wait for the whole prompt, let the screen settle, then say yes."""
    shows(terminal, prompt)
    terminal.drain(0.5)
    terminal.send(b"y")


def script(path, body):
    head = f"#!{sys.executable}" if len(sys.executable) < 100 and " " not in sys.executable else \
        f'#!/bin/sh\n"exec" "{sys.executable}" "$0" "$@"'
    path.write_text(f"{head}\n{body}", encoding="utf-8")
    path.chmod(0o700)


class Turns:
    """A fixture agent for `noko send` and the SEND options that name it."""

    def __init__(self, box, scenario="ok"):
        self.box = box
        folder = private(box.base / "bin")
        self.exe = folder / "claude"
        script(self.exe, FAKE)
        Path(f"{self.exe}.cfg").write_text(json.dumps({"scenario": scenario, "models": []}))
        agent_home = private(box.base / "agent-home")
        self.send = ["--authorize-launch", "--agent", "claude-code", "--executable", self.exe,
                     "--home", agent_home, "--model", "fixture-model", "--working-dir", box.cwd]
        self.db = box.home / cli.APP / "drones" / "drones.db"

    def launches(self):
        path = Path(f"{self.exe}.obs")
        if not path.exists():
            return []
        records = [json.loads(line) for line in path.read_text().splitlines() if line.endswith("}")]
        return [r for r in records if "argv" in r]

    def release(self):
        Path(f"{self.exe}.release").touch()

    def rows(self):
        if not self.db.exists():
            return []
        con = sqlite3.connect(f"file:{self.db}?mode=ro", uri=True, timeout=10)
        try:
            names = ("topic", "text", "state", "cancel_requested")
            return [dict(zip(names, r)) for r in
                    con.execute("SELECT topic, text, state, cancel_requested FROM drones ORDER BY id")]
        finally:
            con.close()

    def state_is(self, state):
        rows = self.rows()
        return len(rows) == 1 and rows[0]["state"] == state

    def open(self):
        return open_tui(self.box, "--topic", "general", *self.send)


def group_gone(pgid):
    def gone():
        try:
            os.killpg(pgid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        return False
    wait(gone, ("the agent's process group", pgid))


def write_message(terminal, *lines):
    terminal.send(b"m")
    shows(terminal, "Message> ")
    for number, line in enumerate(lines):
        if number:
            terminal.send(b"\t")
            shows(terminal, lines[number - 1])
        terminal.send(line.encode())
        shows(terminal, "Message> " + line)
    terminal.send(b"\r")


def case_a():
    """An empty HOME shows the default topic and nothing to do, and stays empty."""
    box = cli.Box("a")
    for args, expected in ((["--topics"], "topic:general"), (["--needs-you"], "Nothing needs you.")):
        terminal = open_tui(box, *args)
        try:
            shows(terminal, expected)
            quit_cleanly(terminal)
        finally:
            terminal.close()
    check(tree(box.home) == {}, "a read created entries", sorted(tree(box.home)))


def case_b():
    """One sent message is one stored turn and one launch, and its answer opens."""
    box = cli.Box("b")
    turns = Turns(box)
    terminal = turns.open()
    try:
        shows(terminal, "No turns yet. Press m to write.")
        write_message(terminal, "say it")
        wait(lambda: turns.state_is(COMPLETED), ("a completed turn", turns.rows()))
        check(turns.rows()[0]["text"] == "say it" and turns.rows()[0]["topic"] == "topic:general", turns.rows())
        check(len(turns.launches()) == 1, "launches", turns.launches())
        shows(terminal, "> Completed")
        terminal.send(b"\r")
        shows(terminal, "you: say it")
        shows(terminal, "claude-code: answer-of-claude")
        quit_cleanly(terminal)
    finally:
        terminal.close()


def case_c():
    """Tab ends a line of the message."""
    box = cli.Box("c")
    turns = Turns(box)
    terminal = turns.open()
    try:
        shows(terminal, "No turns yet.")
        write_message(terminal, "one", "two")
        wait(lambda: turns.state_is(COMPLETED), ("a completed turn", turns.rows()))
        check(turns.rows()[0]["text"] == "one\ntwo", turns.rows())
        quit_cleanly(terminal)
    finally:
        terminal.close()


def held_turn(name):
    box = cli.Box(name)
    turns = Turns(box, "gate")
    terminal = turns.open()
    try:
        shows(terminal, "No turns yet.")
        write_message(terminal, "wait")
        wait(turns.launches, "the fixture started")
        wait(lambda: turns.state_is(RUNNING), ("a running turn", turns.rows()))
        shows(terminal, "> Running")
    except BaseException:
        turns.release()
        terminal.close()
        raise
    return turns, terminal


def case_d():
    """A confirmed cancel ends the turn and the agent's processes."""
    turns, terminal = held_turn("d")
    try:
        terminal.send(b"c")
        confirm(terminal, "Cancel turn ")
        shows(terminal, "cancellation requested")
        wait(lambda: turns.state_is(CANCELLED), ("a cancelled turn", turns.rows()))
        check(turns.rows()[0]["cancel_requested"] == 1, turns.rows())
        group_gone(turns.launches()[0]["pgid"])
        quit_cleanly(terminal)
    finally:
        turns.release()
        terminal.close()


def case_e():
    """A refused or unseen confirmation cancels nothing."""
    turns, terminal = held_turn("e")
    try:
        terminal.send(b"c")
        shows(terminal, "Cancel turn ")
        terminal.send(b"n")
        shows(terminal, "nothing was done")
        terminal.send(b"cy")
        shows(terminal, "Cancel turn ")
        terminal.drain(2.5)
        check(turns.rows()[0]["cancel_requested"] == 0, "an unconfirmed key cancelled", turns.rows())
        terminal.send(b"n")
        turns.release()
        wait(lambda: turns.state_is(COMPLETED), ("a completed turn", turns.rows()))
        check(turns.rows()[0]["cancel_requested"] == 0, turns.rows())
        quit_cleanly(terminal)
    finally:
        turns.release()
        terminal.close()


def case_f():
    """A turn goes on after the screen is gone."""
    turns, terminal = held_turn("f")
    try:
        quit_cleanly(terminal)
        check(b"1 still running: noko drone list" in terminal.raw, "no last line", terminal.raw[-300:])
        check(turns.state_is(RUNNING), turns.rows())
        turns.release()
        wait(lambda: turns.state_is(COMPLETED), ("a completed turn", turns.rows()))
    finally:
        turns.release()
        terminal.close()


def case_g():
    """Without launch options nothing is sent and no store is made."""
    box = cli.Box("g")
    terminal = open_tui(box, "--topic", "general")
    try:
        shows(terminal, "Start with --authorize-launch to write.")
        write_message(terminal, "hello")
        shows(terminal, "start with --authorize-launch to do this")
        check(not (box.home / cli.APP / "drones").exists(), "a drone store was made", sorted(tree(box.home)))
        quit_cleanly(terminal, b"\x03")
    finally:
        terminal.close()
    check(tree(box.home) == {}, "entries were made", sorted(tree(box.home)))


class Proposals:
    def __init__(self, box):
        self.box = box
        private(box.home / ".noko")
        self.root = private(box.home / cli.APP)
        self.db = self.root / "bot" / "orchestrator.sqlite"

    def add(self, ident, drone, age):
        done = subprocess.run([SEED, str(self.root), ident, drone, '{"do":"' + ident + '"}', str(age)],
                              env=self.box.env(), capture_output=True, timeout=WAIT)
        check(done.returncode == 0, "seed", done)

    def query(self, sql):
        con = sqlite3.connect(f"file:{self.db}?mode=ro", uri=True, timeout=10)
        try:
            return con.execute(sql).fetchall()
        finally:
            con.close()

    def status(self, ident):
        return self.query(f"SELECT status FROM proposals WHERE proposal_id = '{ident}'")[0][0]

    def tokens(self):
        return self.query("SELECT count(*) FROM approval_tokens")[0][0]

    def continuations(self):
        return self.query("SELECT proposal_id FROM inbox_commands WHERE command_kind = 'ContinueApproved'")


def case_h():
    """Approve one proposal and reject the other from their opened screens."""
    box = cli.Box("h")
    proposals = Proposals(box)
    proposals.add("p-a", "drone-1", 100)
    proposals.add("p-b", "drone-2", 50)
    terminal = open_tui(box, "--needs-you")
    try:
        shows(terminal, "> approval  p-a  drone drone-1")
        terminal.send(b"a")
        shows(terminal, "open it first")
        terminal.send(b"\r")
        shows(terminal, '{"do":"p-a"}')
        terminal.send(b"a")
        confirm(terminal, "Approve p-a? y yes / n no")
        shows(terminal, "approved")
        check(proposals.status("p-a") == "Approved" and proposals.status("p-b") == "Pending", "after approve")
        check(proposals.tokens() == 1 and proposals.continuations() == [("p-a",)], "one token and continuation")
        terminal.send(b"b")
        shows(terminal, "> approval  p-b  drone drone-2")
        hides(terminal, "approval  p-a")
        terminal.send(b"\r")
        shows(terminal, '{"do":"p-b"}')
        terminal.send(b"x")
        confirm(terminal, "Reject p-b? y yes / n no")
        shows(terminal, "rejected")
        check(proposals.status("p-b") == "Rejected", "after reject")
        check(proposals.tokens() == 1 and proposals.continuations() == [("p-a",)], "a rejection issued rights")
        quit_cleanly(terminal)
    finally:
        terminal.close()


def case_i():
    """A decision made elsewhere closes the open prompt."""
    box = cli.Box("i")
    proposals = Proposals(box)
    proposals.add("p-a", "drone-1", 100)
    terminal = open_tui(box, "--needs-you")
    try:
        shows(terminal, "> approval  p-a")
        terminal.send(b"\r")
        shows(terminal, '{"do":"p-a"}')
        terminal.send(b"a")
        shows(terminal, "Approve p-a? y yes / n no")
        box.ok("drone", "approve", "p-a", "--reject", "--store", str(proposals.root))
        shows(terminal, "it changed; nothing was done")
        terminal.send(b"y")
        terminal.drain(2.5)
        check(proposals.status("p-a") == "Rejected" and proposals.tokens() == 0, "the other decision stands")
        quit_cleanly(terminal)
    finally:
        terminal.close()


class Waiting:
    """A claude fixture and the grant of `workflow run` and `workflow continue`."""

    def __init__(self, box):
        self.box = box
        self.questions = {}
        self.claude = box.base / "claude"
        script(self.claude, CLAUDE_FIXTURE)
        self.agent_home = private(box.base / "agent-home")
        rules = [{"prompt": p, "action": "reply", "text": f"{p}-out"} for p in ("left", "right", "true", "false")]
        (self.agent_home / "script.json").write_text(json.dumps({"rules": rules}))
        self.workflow = box.base / "wf.json"
        self.workflow.write_text(json.dumps(pty_terminal.waiting_workflow()))
        private(box.home / ".noko")
        private(box.home / cli.APP)
        private(box.home / cli.RUNS)

    def grant(self, workdir):
        folder = self.box.base / workdir
        if not folder.exists():
            private(folder)
        return ["--authorize-launch", "--claude", self.claude, "--workdir", folder, "--home", self.agent_home]

    def run(self, number, workdir):
        store = private(self.box.home / cli.RUNS / str(number))
        out = self.box.ok("workflow", "run", "--store", str(store), "--run-id", str(number),
                          *map(str, self.grant(workdir)), str(self.workflow))
        view = json.loads(out)
        check("pending_question" in view, "the run is not waiting", out)
        self.questions[number] = view["pending_question"]
        return store

    def prompts(self):
        log = self.agent_home / "launches.log"
        return [json.loads(line)["prompt"] for line in log.read_text().splitlines()] if log.exists() else []


def case_j():
    """A yes reaches the waiting run; a grant of another run is refused."""
    box = cli.Box("j")
    waiting = Waiting(box)
    first = waiting.run(1, "wd")
    second = waiting.run(2, "other")
    terminal = open_tui(box, "--needs-you", *waiting.grant("wd"))
    try:
        shows(terminal, "> question  2")
        terminal.send(b"j")
        shows(terminal, "> question  1")
        terminal.send(b"\r")
        shows(terminal, "Proceed?")
        terminal.send(b"a")
        confirm(terminal, "Answer yes to run 1? y yes / n no")
        shows(terminal, "answer sent; the run goes on")

        def state():
            return box.ok("tui", "--store", str(first), "--run-id", "1")

        wait(lambda: b"Succeeded" in state(), "run 1 completed")
        check("true" in waiting.prompts() and "false" not in waiting.prompts(), "the answer", waiting.prompts())
        terminal.send(b"b")
        hides(terminal, "question  1")
        before = pty_terminal.tree(second)
        shows(terminal, "> question  2")
        terminal.send(b"\r")
        shows(terminal, "Proceed?")
        terminal.send(b"a")
        confirm(terminal, "Answer yes to run 2? y yes / n no")
        shows(terminal, "denied")
        check(pty_terminal.tree(second) == before, "a refused answer changed the run")
        quit_cleanly(terminal)
    finally:
        terminal.close()


def owner_check(binary):
    """Run the list test and distinguish an external holder from grant refusal."""
    box = cli.Box("owner")
    waiting = Waiting(box)
    waiting.run(1, "wd")
    second = waiting.run(2, "other")
    unsafe = private(box.home / cli.RUNS / "3")
    unsafe.chmod(0o777)
    subprocess.run([binary, f"-tests:{OWNER_TEST_NAME}"], check=True, timeout=30, cwd=box.cwd,
                   env=box.env(NOKO_TUI_OWNER_FIXTURE=str(box.home)))

    question = waiting.questions[2]
    args = ["workflow", "continue", "--store", str(second), "--run-id", "2",
            "--question-id", question["id"], "--if-revision", question["revision"],
            "--answer", "true", *map(str, waiting.grant("wd"))]
    launch_log = waiting.agent_home / "launches.log"
    before = tree(second), launch_log.read_bytes()
    locks = list(second.rglob("owner.lock"))
    check(len(locks) == 1, "expected one existing owner lock", locks)

    def refused_as(code):
        result = subprocess.run([NOKO, *args], capture_output=True, stdin=subprocess.DEVNULL,
                                timeout=10, cwd=box.cwd, env=box.env())
        check(result.returncode == 1 and result.stdout == b"" and
              result.stderr == f"noko: workflow continue: {code}\n".encode(), "continue result", result)
        check((tree(second), launch_log.read_bytes()) == before, "a refused answer changed the store or launches")
        print(f"workflow continue exit {result.returncode}: {code}, store and launches unchanged", flush=True)

    with locks[0].open("r+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            refused_as("busy_acquire")
        finally:
            fcntl.flock(lock, fcntl.LOCK_UN)
    refused_as("denied")


def case_k():
    """Usage and redirected output touch neither the terminal nor HOME."""
    box = cli.Box("k")
    usage = lambda e: e.startswith(b"noko tui\n")
    box.exits(2, usage, "tui", "--topics", "--detach")
    box.exits(2, usage, "tui", "--topic", "Bad!")
    box.exits(2, usage, "tui", "--topic")
    box.exits(2, usage, "tui", "--needs-you", "--authorize-launch")
    for args in (["--topics"], ["--topic", "general"], ["--needs-you"]):
        box.exits(1, b"noko: tui: this screen needs a terminal\n", "tui", *args)
    check(tree(box.home) == {}, "entries were made", sorted(tree(box.home)))


CASES = [case_a, case_b, case_c, case_d, case_e, case_f, case_g, case_h, case_i, case_j, case_k]


def main():
    if OWNER_TEST is not None:
        owner_check(OWNER_TEST)
        return
    selected = [c for c in CASES if ONLY is None or c.__name__[-1].upper() == ONLY]
    check(selected, "no such case", ONLY)
    for case in selected:
        letter = case.__name__[-1].upper()
        try:
            case()
        except Exception as error:  # every failure names its case
            print(f"FAIL case {letter}: {type(error).__name__}: {error}", file=sys.stderr, flush=True)
            sys.exit(1)
        print("ok case", letter, flush=True)
    if ONLY is None:
        print(f"tui topics PTY cases passed: {len(selected)}")


main()
