"""Injected interruption cuts: kill a looping writer mid-append sequence,
then reopen twice and require an old-or-new complete image with no loss of
any acknowledged revision."""
import os
import select
import signal
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "runhost"))
from scratch import fixture_directory

_buffers = {}


def read_line(proc, timeout=30):
    buf = _buffers.setdefault(proc.pid, b"")
    while b"\n" not in buf:
        ready, _, _ = select.select([proc.stdout], [], [], timeout)
        if not ready:
            raise TimeoutError("no child response")
        chunk = proc.stdout.read1(4096)
        if not chunk:
            return None
        buf += chunk
    line, buf = buf.split(b"\n", 1)
    _buffers[proc.pid] = buf
    return line.decode().rstrip()


def verify(binary, root):
    proc = subprocess.run([binary, "verify", root], timeout=30, capture_output=True, text=True)
    if proc.returncode or proc.stderr:
        raise ValueError(f"verify failed rc={proc.returncode} err={proc.stderr!r} out={proc.stdout!r}")
    parts = proc.stdout.strip().split()
    # verify rev N terminal T
    rev = int(parts[2])
    term = int(parts[4])
    return rev, term


def check(binary, evidence, kill_after):
    with fixture_directory(evidence) as work:
        proc = subprocess.Popen([binary, "loop", work], stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        acked = []
        try:
            for _ in range(kill_after):
                line = read_line(proc)
                if line is None or not line.startswith("rev "):
                    raise ValueError(f"expected ack line, got {line!r}")
                acked.append(int(line.split()[1]))
            proc.send_signal(signal.SIGKILL)
            proc.wait(timeout=15)
            # Drain any ack lines the child printed before dying.
            while True:
                line = read_line(proc, timeout=2)
                if line is None:
                    break
                if line.startswith("rev "):
                    acked.append(int(line.split()[1]))
                elif line.startswith("terminal "):
                    acked.append(int(line.split()[2]))
                else:
                    raise ValueError(f"unexpected child line {line!r}")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=15)
            err = proc.stderr.read().decode()
            proc.stdout.close()
            proc.stderr.close()
        if err:
            raise ValueError(f"child stderr {err!r}")
        last = acked[-1]
        rev1, term1 = verify(binary, work)
        rev2, term2 = verify(binary, work)
        if rev1 != rev2 or term1 != term2:
            raise ValueError(f"reopen disagreement {rev1}/{term1} vs {rev2}/{term2}")
        if rev1 < last or rev1 > last + 1:
            raise ValueError(f"reopened rev {rev1} outside [{last},{last + 1}]")
        killed_ok = rev1 >= last
        return last, rev1, term1, killed_ok


def paused_cut(binary, evidence, point, revision):
    """One loop writer killed where `point` pauses it for `revision`, and only
    there: the pause announces itself and the child ends by the signal. Returns
    the acknowledged revisions and the two revisions rebuilt afterwards."""
    with fixture_directory(evidence) as work:
        env = dict(os.environ, RUNSTORE_CUT="%s %d" % (point, revision))
        # The pause reads this pipe, which stays open until after the kill.
        proc = subprocess.Popen([binary, "loop", work], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=env)
        acked = []
        try:
            while True:
                line = read_line(proc)
                if line == "paused %s %d" % (point, revision):
                    break
                if line is None or not line.startswith("rev "):
                    raise ValueError(f"no pause at {point} {revision}, got {line!r}")
                acked.append(int(line.split()[1]))
            proc.send_signal(signal.SIGKILL)
            proc.wait(timeout=15)
            if proc.returncode != -signal.SIGKILL:
                raise ValueError(f"the paused writer ended with {proc.returncode}, not by the kill")
            while True:
                line = read_line(proc, timeout=2)
                if line is None:
                    break
                raise ValueError(f"a line after the pause {line!r}")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=15)
            err = proc.stderr.read().decode()
            proc.stdin.close()
            proc.stdout.close()
            proc.stderr.close()
            _buffers.pop(proc.pid, None)
        if err:
            raise ValueError(f"child stderr {err!r}")
        first, _ = verify(binary, work)
        second, _ = verify(binary, work)
        return acked, first, second


def after_rename(acked, first, second):
    """publication.qnt after_rename_run in model terms, relative to the last
    acknowledged seed: head one and ack zero."""
    seed = acked[-1]
    return first == second and first - seed == 1 and first not in acked


def link_after_rename(binary, evidence):
    """Only a kill between selection and acknowledgement shows the witness. The
    cut before the rename and the cut after the acknowledgement must not."""
    for point, links in (("selected", True), ("staged", False), ("acked", False)):
        acked, first, second = paused_cut(binary, evidence, point, 5)
        if first != second:
            raise ValueError(f"reopen disagreement at {point}: {first} vs {second}")
        if after_rename(acked, first, second) != links:
            raise ValueError(f"cut at {point}: acked {acked[-1]} reopened {first}")
        print(f"paused cut {point} last_ack={acked[-1]} reopened={first} links={int(links)}")


def complete(binary, evidence):
    with fixture_directory(evidence) as work:
        proc = subprocess.run([binary, "loop", work], timeout=120, capture_output=True, text=True)
        if proc.returncode or proc.stderr:
            raise ValueError(f"loop completion failed rc={proc.returncode} err={proc.stderr!r}")
        lines = proc.stdout.strip().splitlines()
        if not lines[-1].startswith("terminal rev "):
            raise ValueError(f"no terminal line in {lines[-3:]!r}")
        final = int(lines[-1].split()[2])
        rev, term = verify(binary, work)
        if rev != final or term != 1:
            raise ValueError(f"terminal verify mismatch rev={rev} term={term} final={final}")
        return final


if __name__ == "__main__":
    binary = Path(sys.argv[1])
    evidence = Path(sys.argv[2])
    # Deterministic ack-boundary kills spanning create (1), the seed
    # Reserve/Dispatch/Complete wave (3, 9), and the final pre-terminal
    # revision (30). Each reopen must land in [last_ack, last_ack+1]:
    # never below an acknowledged revision, never more than the single
    # in-flight successor past it.
    for kill_after in (1, 3, 9, 30):
        last, rev, term, ok = check(binary, evidence, kill_after)
        print(f"cut kill_after={kill_after} last_ack={last} reopened={rev} terminal={term}")
        if not ok:
            raise ValueError("acknowledged revision lost")
    if len(sys.argv) > 3:
        link_after_rename(Path(sys.argv[3]), evidence)
    final = complete(binary, evidence)
    print(f"terminal rev={final}")
    print("cuts passed")
