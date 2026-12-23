"""Headless PTY checks of `noko tui` input with an independent screen oracle.

Usage: python -B pty_check.py NOKO_BINARY WORK_DIR

WORK_DIR is private and empty. HOME, XDG, temporary files and the store stay
inside it. The workflow is the synthetic fanout example. Nothing else is read
or written. The screen is rebuilt from the ANSI stream across differential
frames with widths taken from unicodedata, not from the program under test.
"""
import codecs
import fcntl
import os
import pty
import re
import select
import struct
import subprocess
import sys
import termios
import time
import unicodedata
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
START, END = b"\x1b[200~", b"\x1b[201~"
CSI = re.compile(r"\x1b\[(\??)([0-9;]*)([A-Za-z])")


class Screen:
    def __init__(self, rows, cols):
        self.decoder = codecs.getincrementaldecoder("utf-8")()
        self.pending = ""
        self.modes = []
        self.resize(rows, cols)

    def resize(self, rows, cols):
        self.rows, self.cols = rows, cols
        self.cells = [[" "] * cols for _ in range(rows)]
        self.y = self.x = 0

    def feed(self, data):
        text = self.pending + self.decoder.decode(data)
        self.pending = ""
        i = 0
        while i < len(text):
            if text[i] == "\x1b":
                match = CSI.match(text, i)
                if not match:
                    self.pending = text[i:]
                    assert len(self.pending) < 16, repr(self.pending)
                    return
                private, args, final = match.groups()
                if private:
                    self.modes.append(args + final)
                elif final == "H":
                    row, col = (int(v) for v in args.split(";"))
                    self.y, self.x = row - 1, col - 1
                elif final == "J":
                    self.cells = [[" "] * self.cols for _ in range(self.rows)]
                else:
                    assert final == "m", match.group()
                i = match.end()
                continue
            self.put(text[i])
            i += 1

    def put(self, char):
        inside = 0 <= self.y < self.rows
        if unicodedata.combining(char):
            if inside:
                x = min(self.x, self.cols) - 1
                while x > 0 and self.cells[self.y][x] == "":
                    x -= 1
                self.cells[self.y][x] += char
            return
        width = 2 if unicodedata.east_asian_width(char) in "WF" else 1
        if inside and self.x + width <= self.cols:
            self.cells[self.y][self.x] = char
            if width == 2:
                self.cells[self.y][self.x + 1] = ""
        self.x += width

    def row(self, y):
        return "".join(self.cells[y])

    def footer(self):
        return self.row(self.rows - 1)

    def selected(self):
        found = [self.row(y) for y in range(self.rows) if self.row(y).startswith("> ")]
        return found[0].split()[2] if len(found) == 1 else None


class Terminal:
    def __init__(self, cmd, env, rows=12, cols=80):
        self.master, self.slave = pty.openpty()
        self.saved = termios.tcgetattr(self.slave)
        self.screen = Screen(rows, cols)
        self.raw = b""
        self.size(rows, cols)
        self.proc = subprocess.Popen(cmd, stdin=self.slave, stdout=self.slave, stderr=subprocess.PIPE, env=env)

    def size(self, rows, cols):
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

    def resize(self, rows, cols):
        self.drain(0.05)
        self.screen.resize(rows, cols)
        self.size(rows, cols)

    def drain(self, seconds):
        limit = time.monotonic() + seconds
        while True:
            ready, _, _ = select.select([self.master], [], [], max(0, limit - time.monotonic()))
            if not ready:
                return
            data = os.read(self.master, 65536)
            self.raw += data
            self.screen.feed(data)

    def until(self, predicate, what, seconds=10):
        limit = time.monotonic() + seconds
        while not predicate(self.screen):
            assert time.monotonic() < limit, (what, [self.screen.row(y) for y in range(self.screen.rows)])
            assert self.proc.poll() is None, (what, self.proc.returncode, self.raw[-300:])
            self.drain(0.02)

    def footer(self, text):
        want = text + " " * (self.screen.cols - sum(
            0 if unicodedata.combining(c) else 2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in text))
        self.until(lambda s: s.footer() == want, ("footer", text))

    def send(self, data, gap=None):
        """Write at once, or one fragment per poll of the program."""
        parts = [data] if gap is None else [data[i:i + 1] for i in range(len(data))]
        for part in parts:
            os.write(self.master, part)
            self.drain(gap or 0.01)

    def finish(self, code, seconds=12, feed=None):
        limit = time.monotonic() + seconds
        while self.proc.poll() is None:
            assert time.monotonic() < limit, "the program did not exit"
            if feed:
                os.write(self.master, feed)
            self.drain(0.1)
        self.drain(0.2)
        error = self.proc.stderr.read()
        assert self.proc.returncode == code, (self.proc.returncode, error)
        assert error == (b"" if code == 0 else b"noko tui: terminal or status refresh failed\n"), error
        assert termios.tcgetattr(self.slave) == self.saved, "terminal attributes were not restored"
        order = [b"\x1b[?1049h", b"\x1b[?2004h", b"\x1b[?2004l", b"\x1b[?1049l"]
        places = [self.raw.index(mode) for mode in order]
        assert places == sorted(places) and all(self.raw.count(mode) == 1 for mode in order), places

    def close(self):
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait()
        self.proc.stderr.close()
        os.close(self.master)
        os.close(self.slave)


def snapshot(store):
    return {str(p.relative_to(store)): p.read_bytes() for p in sorted(store.rglob("*")) if p.is_file()}


def main():
    exe, work = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    env = {"PATH": os.environ["PATH"], "LANG": "C"}
    for name in ("HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "TMPDIR", "TMP", "TEMP"):
        directory = work / name.lower()
        directory.mkdir()
        env[name] = str(directory)
    store = work / "store"
    store.mkdir(mode=0o700)
    args = ["--store", str(store), "--run-id", "1"]
    cmd = [str(exe), "tui", *args]

    def run(argv):
        return subprocess.run(argv, capture_output=True, env=env, cwd=ROOT, timeout=60)

    assert run([str(exe), "workflow", "run", *args, "examples/workflows/fanout.json"]).returncode == 0
    status = run([str(exe), "workflow", "status", *args])
    assert status.returncode == 0
    files = snapshot(store)
    assert files

    plain = run(cmd)
    assert plain.returncode == 0 and plain.stderr == b"" and b"\x1b" not in plain.stdout
    assert plain.stdout.count(b"Attempt ") == 4 and b"Find>" not in plain.stdout and b"q quit" not in plain.stdout
    assert run(cmd[:-1] + ["01"]).returncode == 2
    assert run(cmd + ["--find"]).returncode == 2
    assert run([str(exe), "tui", "--store", str(work / "absent"), "--run-id", "1"]).returncode != 0
    assert not (work / "absent").exists()
    help_text = run([str(exe), "tui", "--help"])
    assert b"/ find" in help_text.stdout and b"Ctrl-G cancel" in help_text.stdout

    cases = []

    def case(function, rows=12, cols=80):
        terminal = Terminal(cmd, env, rows, cols)
        try:
            terminal.until(lambda s: "q quit" in s.footer(), "start")
            function(terminal)
            cases.append(function.__name__)
        finally:
            terminal.close()

    hints = "j/k move   r refresh   q quit   / find"

    def paste_is_inert(t):
        assert t.screen.selected() == "1"
        t.send(b"/")
        t.footer("Find> ")
        t.send(START + b"/jjrq" + END, gap=0.02)
        t.footer("Find> /jjrq")
        assert t.screen.selected() == "1"
        t.send(b"\x07")
        t.footer(hints)
        t.send(b"/a")
        t.send(START + b"q\x1b[31m\x03\x04\r" + END)
        t.footer("Find> a  paste refused")
        t.send(b"\x07")
        t.send(START + b"qjjr" + END, gap=0.02)
        t.footer("paste ignored")
        assert t.screen.selected() == "1"
        t.send(b"q")
        t.finish(0)

    def fullwidth_find(t):
        t.send(b"/")
        t.send("Attempt ４".encode(), gap=0.03)
        t.footer("Find> Attempt ４")
        assert t.screen.selected() == "1"
        t.send(b"\r")
        t.until(lambda s: s.selected() == "4", "fullwidth match")
        t.footer(hints)
        t.send(b"/jjj\x07k")
        t.until(lambda s: s.selected() == "3", "navigation after cancel")
        t.send(b"r")
        t.send(b"/zzz\r")
        t.footer("Find> zzz  no match")
        assert t.screen.selected() == "3"
        t.send(b"\x04")
        t.footer("Find> zzz  Ctrl-G cancels")
        t.send(b"\x03")
        t.finish(0)

    def clipping_and_resize(t):
        t.send(b"/e")
        t.send(b"\xcc")
        t.resize(1, 8)
        t.until(lambda s: s.row(0).startswith("Noko"), "title at 1 by 8")
        t.resize(12, 80)
        t.send(b"\x81")
        t.send("界".encode(), gap=0.15)
        t.footer("Find> e\u0301界")
        t.resize(12, 9)
        t.footer("Find> e\u0301界")
        assert t.screen.cells[11][8] == ""
        t.resize(12, 8)
        t.footer("Find> 界")
        t.resize(12, 7)
        t.footer("Find> ")
        t.resize(12, 80)
        t.footer("Find> e\u0301界")
        t.send(b"\x7f")
        t.footer("Find> e\u0301")
        t.send(b"\x08")
        t.footer("Find> ")
        t.send("é".encode())
        t.footer("Find> é")
        t.send(b"\x7f")
        t.send("\u0301".encode())
        t.footer("Find> " + "  text refused")
        t.send(b"\xff")
        t.footer("Find> " + "  text refused")
        t.send(b"\x1b[2")
        t.resize(8, 8)
        t.send(b"00~x\x1b[2")
        t.resize(12, 80)
        t.send(b"01~")
        t.footer("Find> x")
        t.send(b"\x07/e" + "\u0301".encode() * 16)
        t.footer("Find> e" + "\u0301" * 15 + "  text refused")
        t.send(b"\x07/" + b"z" * 257)
        t.footer("Find> " + "z" * 74)
        t.send(b"\x07/" + START + b"z" * 257 + END)
        t.footer("Find> " + "  paste refused")
        t.send(START + b"y" * 256 + END)
        t.footer("Find> " + "y" * 74)
        t.send(b"\x07q")
        t.finish(0)

    def end_of_input_quits(t):
        t.send(b"\x04")
        t.finish(0)

    def missing_end_times_out(t):
        t.send(b"/" + START + b"q")
        started = time.monotonic()
        t.finish(1)
        assert time.monotonic() - started > 3

    def busy_paste_times_out(t):
        t.send(b"/" + START)
        t.finish(1, feed=b"z")

    def unknown_escape_fails(t):
        t.send(b"\x1b[A")
        t.finish(1)

    def oversized_resize_fails(t):
        t.size(12, 5000)
        t.finish(1)

    for function in (paste_is_inert, fullwidth_find, clipping_and_resize, end_of_input_quits,
                     missing_end_times_out, busy_paste_times_out, unknown_escape_fails, oversized_resize_fails):
        case(function)

    after = run([str(exe), "workflow", "status", *args])
    assert after.stdout == status.stdout, "status changed"
    assert snapshot(store) == files, "the store changed"
    assert run(cmd).stdout == plain.stdout
    (work / "plain.txt").write_bytes(plain.stdout)
    print(f"terminal input PTY cases passed: {len(cases)}")
    assert len(cases) == 8


main()
