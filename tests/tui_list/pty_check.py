"""Real `noko tui` sessions with only HOME set, on private headless PTYs.

Usage: python -B pty_check.py NOKO WORK_DIR [--only CASE]

WORK_DIR is private and empty, and no other user can write its ancestors. Every
HOME is new, the environment is built from nothing and the only agent is the
offline fixture. No window is opened and only children started here are
signalled. The first failure of a case prints "FAIL case X: ...".
"""
import importlib.util
import os
from pathlib import Path
import signal
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
NOKO = str(Path(sys.argv[1]).resolve())
WORK = str(Path(sys.argv[2]).resolve())
ONLY = sys.argv[4] if len(sys.argv) > 4 and sys.argv[3] == "--only" else None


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

START, END = b"\x1b[200~", b"\x1b[201~"
DOWN = b"\x1b[B"
NO_RUNS = "No runs yet. Start one with: noko run WORKFLOW"
HINTS = "j/k move   Enter open   r refresh   / find   q quit"
HELP = (b"noko tui\n  Lists your runs. Up/Down or j/k move   Enter open   b back   r refresh   / find   q quit\n"
        b"noko tui --topics [SEND]   noko tui --topic SLUG [SEND]\n"
        b"  Enter open   m write   Tab next line   c cancel a turn   b back   SEND: options of noko send\n"
        b"noko tui --needs-you [GRANT]\n"
        b"  Enter open   a yes   x no   b back   GRANT: grant of noko workflow continue\n"
        b"noko tui --store ROOT --run-id ID\n  j/k move   r refresh   q quit   / find   "
        b"Redirect output for a plain snapshot.\n  While finding: Enter select   Backspace erase   Ctrl-G cancel.\n")
WAIT = 120


def row_text(number, state, workflow="daily", version=1, selected=False):
    text = f"{'> ' if selected else '  '}{number:<6}{state:<14}{workflow}"
    return text + (f"   version {version}" if version else "")


def see(terminal, y, text):
    terminal.until(lambda s: s.row(y).rstrip() == text, (y, text), WAIT)


def starts(terminal, y, text):
    terminal.until(lambda s: s.row(y).startswith(text), (y, text), WAIT)


def open_tui(box, **size):
    return pty_terminal.Terminal([NOKO, "tui"], box.env(), **size)


def quit_cleanly(terminal):
    terminal.send(b"q")
    terminal.finish(0, WAIT)


def two_runs(name):
    box = cli.Box(name)
    box.register()
    box.run_named(1)
    box.run_named(2)
    return box


def case_a():
    """A HOME without any state shows the empty list and creates nothing."""
    box = cli.Box("a")
    terminal = open_tui(box)
    try:
        see(terminal, 2, NO_RUNS)
        see(terminal, 0, "Noko   Runs   0")
        quit_cleanly(terminal)
    finally:
        terminal.close()
    check(tree(box.home) == {}, "a read created entries", sorted(tree(box.home)))


def case_b():
    """Open a run and come back, by key; reading changes no file."""
    box = two_runs("b")
    runs = box.home / cli.RUNS
    before = pty_terminal.tree(runs)
    terminal = open_tui(box)
    try:
        see(terminal, 1, "newest first")
        see(terminal, 2, row_text(2, "Completed", selected=True))
        see(terminal, 3, row_text(1, "Completed"))
        terminal.send(DOWN)
        see(terminal, 3, row_text(1, "Completed", selected=True))
        terminal.send(b"\r")
        see(terminal, 0, "Noko   Run 1   daily   version 1")
        starts(terminal, 1, "Completed   steps ")
        terminal.send(b"b")
        see(terminal, 3, row_text(1, "Completed", selected=True))
        terminal.send(b"\r")
        see(terminal, 0, "Noko   Run 1   daily   version 1")
        terminal.send(b"\x1b")
        see(terminal, 0, "Noko   Runs   2")
        see(terminal, 3, row_text(1, "Completed", selected=True))
        quit_cleanly(terminal)
    finally:
        terminal.close()
    check(pty_terminal.tree(runs) == before, "reading changed a run")


def case_c():
    """A running run changes on the screen when it is cancelled elsewhere."""
    box = cli.Box("c")
    box.register(cli.AGENT)
    agent = cli.Agent(box)
    (agent.record / "mode").write_text("hold")
    held = box.spawn(["run", "ask", *agent.grant])
    terminal = None
    try:
        limit = time.monotonic() + WAIT
        while not agent.starts():
            check(held.poll() is None and time.monotonic() < limit, "the held run never started its agent")
            time.sleep(0.1)
        terminal = open_tui(box)
        see(terminal, 2, row_text(1, "Running", "ask", selected=True))
        terminal.send(b"\r")
        see(terminal, 0, "Noko   Run 1   ask   version 1")
        see(terminal, 1, "Running")
        see(terminal, 2, "Details appear when the run pauses or ends.")
        held.send_signal(signal.SIGINT)
        starts(terminal, 1, "Cancelled")
        held.communicate(timeout=WAIT)
        check(held.returncode == 130, "the reader disturbed the run", held.returncode)
        quit_cleanly(terminal)
    finally:
        if terminal:
            terminal.close()
        if held.poll() is None:
            held.kill()
            held.wait()


def case_d():
    """A run started elsewhere appears and the selection stays."""
    box = cli.Box("d")
    box.register()
    box.run_named(1)
    terminal = open_tui(box)
    try:
        see(terminal, 2, row_text(1, "Completed", selected=True))
        box.run_named(2)
        see(terminal, 2, row_text(2, "Completed"))
        see(terminal, 3, row_text(1, "Completed", selected=True))
        terminal.send(b"\r")
        see(terminal, 0, "Noko   Run 1   daily   version 1")
        quit_cleanly(terminal)
    finally:
        terminal.close()


def case_e():
    """Damaged run folders are named truthfully and left alone."""
    box = cli.Box("e")
    box.register()
    box.run_named(1)
    runs = box.home / cli.RUNS
    private(runs / "5")
    private(runs / "6")
    (runs / "6").chmod(0o755)
    before = tree(box.home)
    terminal = open_tui(box)
    try:
        see(terminal, 1, "newest first")
        see(terminal, 2, row_text(6, "Unreadable", "-", 0, selected=True))
        see(terminal, 3, row_text(5, "Not recorded", "-", 0))
        terminal.send(b"\r")
        see(terminal, 0, "Noko   Run 6")
        see(terminal, 1, "Unreadable")
        see(terminal, 2, "This run cannot be read. More: noko session show 6")
        terminal.send(b"b")
        see(terminal, 0, "Noko   Runs   3")
        terminal.send(b"j")
        see(terminal, 3, row_text(5, "Not recorded", "-", 0, selected=True))
        terminal.send(b"\r")
        see(terminal, 0, "Noko   Run 5")
        see(terminal, 1, "Not recorded")
        see(terminal, 2, "Reserved but not recorded. It is starting, or noko stopped before any step.")
        quit_cleanly(terminal)
    finally:
        terminal.close()
    check(not (runs / "5" / "owner.lock").exists(), "a lock was created")
    check(tree(box.home) == before, "a read changed an entry")


def case_f():
    """Plain output, refusals and the unchanged explicit form."""
    box = two_runs("f")
    plain = box.run("tui")
    wanted = f"Noko   Runs   2\nnewest first\n{row_text(2, 'Completed')}\n{row_text(1, 'Completed')}\n".encode()
    check((plain.returncode, plain.stdout, plain.stderr) == (0, wanted, b""), plain)

    box.exits(2, lambda e: e.startswith(b"noko: tui: HOME is not set"), "tui", home=None)
    box.exits(2, HELP, "tui", "--bogus")

    box.write("daily.json", cli.document(cli.DAILY))
    store = private(box.base / "explicit")
    box.ok("run", "daily.json", "--store", str(store), "--run-id", "1")
    first = box.ok("tui", "--store", str(store), "--run-id", "1")
    check(first.startswith(b"Noko   Run 1   revision ") and b"Attempt 1   Success" in first, first)
    check(box.ok("tui", "--store", str(store), "--run-id", "1") == first, "the explicit form is not stable")

    (box.home / cli.RUNS).chmod(0o755)
    listing = box.run("session", "list")
    check(listing.returncode == 1 and listing.stderr.startswith(b"noko session: "), listing)
    box.exits(1, listing.stderr.replace(b"noko session: ", b"noko: tui: "), "tui")


def case_g():
    """Tiny and normal sizes and unused keys."""
    box = two_runs("g")
    terminal = open_tui(box)
    try:
        see(terminal, 1, "newest first")
        terminal.resize(1, 8)
        terminal.drain(0.5)
        check(terminal.proc.poll() is None, "a tiny terminal ended the program")
        terminal.resize(12, 80)
        see(terminal, 0, "Noko   Runs   2")
        for key in (b"\x1b[D", b"\x1b[5~", b"\x1b[H", b"\x1b[15~"):
            terminal.send(key)
        terminal.drain(1.0)
        see(terminal, 2, row_text(2, "Completed", selected=True))
        see(terminal, 11, HINTS)
        quit_cleanly(terminal)
    finally:
        terminal.close()


def case_h():
    """Pasted text is inert, whole or split inside both markers."""
    box = two_runs("h")
    terminal = open_tui(box)
    try:
        see(terminal, 1, "newest first")
        terminal.send(START + b"\rq" + END)
        see(terminal, 11, "paste ignored")
        see(terminal, 0, "Noko   Runs   2")
        terminal.send(b"j")
        see(terminal, 11, HINTS)
        for part in (START[:3], START[3:] + b"\rq" + END[:3], END[3:]):
            os.write(terminal.master, part)
            time.sleep(0.02)
        see(terminal, 11, "paste ignored")
        see(terminal, 0, "Noko   Runs   2")
        see(terminal, 3, row_text(1, "Completed", selected=True))
        quit_cleanly(terminal)
    finally:
        terminal.close()


CASES = [case_a, case_b, case_c, case_d, case_e, case_f, case_g, case_h]


def main():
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
        print(f"tui list PTY cases passed: {len(selected)}")


main()
