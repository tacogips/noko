"""Run independent macOS lock contenders and verify outcomes after release and kill."""
from pathlib import Path
import select
import signal
import subprocess
import sys


sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "runhost"))
from scratch import fixture_directory

_buffers = {}
# The whole output of a successful run of this script, one row for each scenario.
ROWS = ("release busy=1 committed=1 stale=1 reopens=2", "kill busy=1 committed=1 stale=1 reopens=2")
# A child of the controls: each argument is one write, "-" waits for proceed,
# "!N" exits with N and "?text" writes text to stderr.
CONTROL_CHILD = """import os, sys
for part in sys.argv[1:]:
    if part == "-":
        sys.stdin.buffer.read(1)
    elif part.startswith("!"):
        sys.exit(int(part[1:]))
    elif part.startswith("?"):
        os.write(2, part[1:].encode())
    else:
        os.write(1, part.encode())
"""


def judged(output):
    """Require the release row and then the kill row, and nothing else."""
    if output != "".join(row + "\n" for row in ROWS):
        raise ValueError(f"contention evidence: {output!r}")


def read(proc):
    # Read from the raw descriptor: select() on a buffered file object misses
    # lines the interpreter already buffered past the first readline.
    buf = _buffers.setdefault(proc.pid, b"")
    while b"\n" not in buf:
        ready, _, _ = select.select([proc.stdout], [], [], 15)
        if not ready:
            raise TimeoutError("no child response")
        chunk = proc.stdout.read1(4096) if hasattr(proc.stdout, "read1") else proc.stdout.raw.read(4096)
        if not chunk:
            raise ValueError("missing barrier response")
        buf += chunk
    line, buf = buf.split(b"\n", 1)
    _buffers[proc.pid] = buf
    return line.decode().rstrip()


def proceed(proc):
    proc.stdin.write(b"!")
    proc.stdin.flush()


def wait(proc, code=0):
    """The exit of a child that owes nothing more: no reply that read() buffered
    past the last line, nothing left in either pipe."""
    status = proc.wait(timeout=15)
    rest = _buffers.pop(proc.pid, b"") + proc.stdout.read()
    errors = proc.stderr.read()
    if status != code or rest or errors:
        raise ValueError(f"unexpected child result {status} {rest!r} {errors!r}")


def finish(proc):
    """Kill a child that is still running, close its pipes and drop its buffer,
    so that a later child with the same process id starts empty."""
    if proc.poll() is None:
        proc.kill()
    proc.wait(timeout=15)
    for stream in (proc.stdin, proc.stdout, proc.stderr):
        stream.close()
    _buffers.pop(proc.pid, None)


def controls():
    """One acknowledged reply passes. A further or partial reply, in the same
    write or a later one, a bad exit and anything on stderr do not."""
    def reply(parts):
        proc = subprocess.Popen([sys.executable, "-B", "-c", CONTROL_CHILD, *parts], stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            if read(proc) != "ack":
                raise ValueError("the control child did not reply")
            for part in parts:
                if part == "-":
                    proceed(proc)
            wait(proc)
        finally:
            finish(proc)

    reply(["ack\n"])
    reply(["ack\n", "-"])
    for parts in (["ack\nack\n"], ["ack\n", "-", "ack\n"], ["ack\nac"], ["ack\n", "-", "ac"],
                  ["ack\n", "!3"], ["ack\n", "?warning\n"]):
        try:
            reply(parts)
        except ValueError:
            continue
        raise ValueError(f"contention accepted the child {parts!r}")
    good = "".join(row + "\n" for row in ROWS)
    judged(good)
    release, kill = (row + "\n" for row in ROWS)
    for bad in ("", release, kill, release + release + kill, kill + release, good[:-1], good + "\n",
                good.replace("committed=1", "committed=2")):
        try:
            judged(bad)
        except ValueError:
            continue
        raise ValueError(f"contention accepted the rows {bad!r}")


def check(binary, root, kill):
    def once(mode, expected):
        result = subprocess.run([binary, mode, root], timeout=15, capture_output=True, text=True, check=True)
        if result.stdout.strip() != expected or result.stderr:
            raise ValueError(f"{mode} response mismatch")

    once("fork-owner", "fork owner busy released")
    once("seed", "created 7 1")
    children = []
    try:
        for _ in range(2):
            proc = subprocess.Popen([binary, "race", root], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE)
            children.append(proc)
            if read(proc) != "ready":
                raise ValueError("race startup")
        for proc in children:
            proceed(proc)
        results = [read(proc) for proc in children]
        if sorted(results) != ["busy launches=0", "resolved 7 2 launches=0"]:
            raise ValueError(f"contention {results}")
        winner = children[results.index("resolved 7 2 launches=0")]
        loser = children[results.index("busy launches=0")]
        if read(winner) != "ack 7 2 1 launches=0":
            raise ValueError("winner acknowledgement missing")
        if kill:
            winner.kill()
            wait(winner, -signal.SIGKILL)
        else:
            proceed(winner)
            wait(winner)
        proceed(loser)
        if read(loser) != "stale 7 2 launches=0":
            raise ValueError("stale predecessor accepted")
        wait(loser)
        for _ in range(2):
            once("inspect", "reserved 7 2 1 launches=0")
    finally:
        for proc in children:
            finish(proc)
    print(ROWS[1 if kill else 0], flush=True)


if __name__ == "__main__":
    for kill in (False, True):
        with fixture_directory(Path(sys.argv[2])) as work:
            check(Path(sys.argv[1]), work, kill)
