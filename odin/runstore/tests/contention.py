"""Run independent macOS lock contenders and verify outcomes after release and kill."""
from pathlib import Path
import select
import signal
import subprocess
import sys


sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "runhost"))
from scratch import fixture_directory

_buffers = {}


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
    if proc.wait(timeout=15) != code or proc.stdout.read() or proc.stderr.read():
        raise ValueError(f"unexpected child result {proc.returncode}")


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
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=15)
            for stream in (proc.stdin, proc.stdout, proc.stderr):
                stream.close()
    print("kill" if kill else "release", "busy=1 committed=1 stale=1 reopens=2", flush=True)


if __name__ == "__main__":
    for kill in (False, True):
        with fixture_directory(Path(sys.argv[2])) as work:
            check(Path(sys.argv[1]), work, kill)
