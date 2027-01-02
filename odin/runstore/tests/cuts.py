"""Injected interruption cuts: kill a looping writer mid-append sequence,
then reopen twice and require an old-or-new complete image with no loss of
any acknowledged revision.

Usage: python -B odin/runstore/tests/cuts.py CONSUMER EVIDENCE PAUSING_CONSUMER"""
import os
import re
import select
import signal
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "runhost"))
from scratch import fixture_directory

# Revisions of one whole loop run. Only the last one is terminal.
FINAL = 31
# The acknowledgement counts of the cuts: create, the seed wave twice and the
# last revision before the terminal one.
CUTS = (1, 3, 9, FINAL - 1)
# Where the writer is stopped, and what both reopens must then answer:
# (revision, terminal), and whether that shows publication.qnt after_rename_run.
PAUSED = {"selected": ((5, 0), True), "staged": ((4, 0), False), "acked": ((5, 0), False)}

_buffers = {}


def read_line(proc, timeout=30):
    buf = _buffers.setdefault(proc.pid, b"")
    while b"\n" not in buf:
        ready, _, _ = select.select([proc.stdout], [], [], timeout)
        if not ready:
            raise TimeoutError("no child response")
        chunk = proc.stdout.read1(4096)
        if not chunk:
            if buf:
                raise ValueError(f"the child's last line is cut {buf!r}")
            return None
        buf += chunk
    line, buf = buf.split(b"\n", 1)
    _buffers[proc.pid] = buf
    return line.decode().rstrip()


def acknowledgements(lines):
    """The acknowledged revisions 1, 2, ... of a writer's lines, and whether the
    terminal marker followed them. Only revision FINAL has that marker, and the
    marker acknowledges nothing."""
    acked, terminal = [], False
    for line in lines:
        if len(acked) < FINAL and line == f"rev {len(acked) + 1}":
            acked.append(len(acked) + 1)
        elif not terminal and len(acked) == FINAL and line == f"terminal rev {FINAL}":
            terminal = True
        else:
            raise ValueError(f"not the next acknowledgement after {len(acked)}: {line!r}")
    return acked, terminal


def reopened(output):
    """(revision, terminal) of exactly one verify record."""
    record = re.fullmatch(r"verify rev ([1-9]\d*) terminal ([01])\n", output)
    if record is None:
        raise ValueError(f"not one verify record {output!r}")
    revision, terminal = int(record[1]), int(record[2])
    if revision > FINAL or terminal != (revision == FINAL):
        raise ValueError(f"illegal terminal flag {output!r}")
    return revision, terminal


def require_killed(returncode):
    if returncode != -signal.SIGKILL:
        raise ValueError(f"the writer ended with {returncode}, not by the kill")


def judge_cut(kill_after, returncode, lines, first, second):
    """One cut at `kill_after` acknowledgements: killed, a complete run of at
    least that many (exactly that many at the last cut, where the writer is
    paused), and two equal reopens at the last of them or one past it."""
    require_killed(returncode)
    acked, _ = acknowledgements(lines)
    if first != second:
        raise ValueError(f"reopen disagreement {first} vs {second}")
    if len(acked) < kill_after or (kill_after == FINAL - 1 and len(acked) != kill_after):
        raise ValueError(f"cut at {kill_after}: acknowledged {len(acked)}")
    if not acked[-1] <= first[0] <= acked[-1] + 1:
        raise ValueError(f"reopened {first} after acknowledgements {acked[-1:]}")
    return acked[-1]


def judge_paused(point, returncode, lines, first, second):
    """One cut at a pause: whether it shows the after_rename witness. In model
    terms that is a head one past the last acknowledgement."""
    require_killed(returncode)
    acked, terminal = acknowledgements(lines)
    expected, links = PAUSED[point]
    if terminal or len(acked) != (5 if point == "acked" else 4):
        raise ValueError(f"cut at {point}: acknowledged {acked[-1:]}")
    if first != expected or second != expected:
        raise ValueError(f"cut at {point}: reopened {first} and {second}, expected {expected}")
    if (first[0] - acked[-1] == 1) != links:
        raise ValueError(f"cut at {point}: linkage differs from the fixture")
    return links


def judge_complete(returncode, lines, result):
    acked, terminal = acknowledgements(lines)
    if returncode or not terminal or len(acked) != FINAL or result != (FINAL, 1):
        raise ValueError(f"completion rc={returncode} acknowledged {len(acked)} reopened {result}")
    return acked[-1]


def controls():
    """Each judge accepts its own fixture and refuses what the text alone would
    let through."""
    def run(count):
        return [f"rev {n}" for n in range(1, count + 1)]

    def refused(judge, *args):
        try:
            judge(*args)
        except ValueError:
            return
        raise ValueError(f"{judge.__name__} accepted {args!r}")

    killed = -signal.SIGKILL
    if (judge_cut(3, killed, run(3), (3, 0), (3, 0)) != 3 or
            judge_cut(3, killed, run(3), (4, 0), (4, 0)) != 3 or
            judge_cut(3, killed, run(4), (5, 0), (5, 0)) != 4 or
            judge_cut(30, killed, run(30), (30, 0), (30, 0)) != 30 or
            judge_cut(30, killed, run(30), (31, 1), (31, 1)) != 30):
        raise ValueError("a good cut was refused")
    for code, lines in ((0, run(3)), (-signal.SIGTERM, run(3)), (killed, ["rev 1", "rev 3", "rev 2"]),
                        (killed, ["rev 1", "rev 2", "rev 3", "rev 3"]), (killed, run(3) + ["rev  4"]),
                        (killed, run(2) + ["terminal rev 3"])):
        refused(judge_cut, 3, code, lines, (3, 0), (3, 0))
    refused(judge_cut, 3, killed, run(3), (3, 0), (4, 0))
    refused(judge_cut, 3, killed, run(3), (2, 0), (2, 0))
    refused(judge_cut, 3, killed, run(3), (5, 0), (5, 0))
    # A transcript short of its cut, marked terminal early or past the pause.
    refused(judge_cut, 30, killed, run(29), (30, 0), (30, 0))
    refused(judge_cut, 30, killed, run(31), (31, 1), (31, 1))
    refused(judge_cut, 3, killed, run(2) + ["terminal rev 2"], (3, 0), (3, 0))
    refused(judge_cut, 3, killed, run(3) + ["terminal rev 3"], (3, 0), (3, 0))
    refused(judge_cut, 3, killed, run(4), (3, 0), (3, 0))
    for point, count in (("selected", 4), ("staged", 4), ("acked", 5)):
        expected, links = PAUSED[point]
        if judge_paused(point, killed, run(count), expected, expected) != links:
            raise ValueError(f"the {point} fixture was misjudged")
    refused(judge_paused, "selected", killed, run(4), (5, 0), (5, 1))
    refused(judge_paused, "selected", killed, run(4), (4, 0), (4, 0))
    refused(judge_paused, "staged", killed, run(3), (4, 0), (4, 0))
    refused(judge_paused, "acked", 0, run(5), (5, 0), (5, 0))
    if reopened("verify rev 31 terminal 1\n") != (31, 1):
        raise ValueError("a good verify record was refused")
    for output in ("", "verify rev 5 terminal 0", "verify rev 5 terminal 0\nmore\n",
                   "verify rev 5 terminal 0\nverify rev 5 terminal 0\n", "check rev 5 terminal 0\n",
                   "verify rev 5 terminal 1\n", "verify rev 31 terminal 0\n", "verify rev 5 terminal 2\n"):
        refused(reopened, output)
    if judge_complete(0, run(31) + ["terminal rev 31"], (31, 1)) != 31:
        raise ValueError("a good completion was refused")
    refused(judge_complete, 0, run(31), (31, 1))
    refused(judge_complete, 0, run(30) + ["terminal rev 30"], (30, 0))


def verify(binary, root):
    proc = subprocess.run([binary, "verify", root], timeout=30, capture_output=True, text=True)
    if proc.returncode or proc.stderr:
        raise ValueError(f"verify failed rc={proc.returncode} err={proc.stderr!r} out={proc.stdout!r}")
    return reopened(proc.stdout)


def killed_writer(binary, work, ready, pause=None):
    """One loop writer, killed once `ready` holds of the lines read so far. With
    `pause` the writer stops itself at that point, so the kill cannot lose the
    race with its end. Returns the wait status and every line but the pause
    announcement, those drained after the kill included."""
    env = None if pause is None else dict(os.environ, RUNSTORE_CUT=pause)
    # A paused writer reads this pipe, which stays open until after the kill.
    proc = subprocess.Popen([binary, "loop", work], stdin=subprocess.DEVNULL if pause is None else subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    lines = []
    try:
        while not ready(lines):
            line = read_line(proc)
            if line is None:
                raise ValueError(f"the writer ended early after {lines[-3:]!r}")
            lines.append(line)
        proc.send_signal(signal.SIGKILL)
        proc.wait(timeout=15)
        while (line := read_line(proc, timeout=2)) is not None:
            if pause is not None and ready(lines):
                raise ValueError(f"a line after the pause {line!r}")
            lines.append(line)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=15)
        err = proc.stderr.read().decode()
        if proc.stdin is not None:
            proc.stdin.close()
        proc.stdout.close()
        proc.stderr.close()
        _buffers.pop(proc.pid, None)
    if err:
        raise ValueError(f"child stderr {err!r}")
    announced = f"paused {pause}"
    if pause is not None:
        if not lines or lines[-1] != announced:
            raise ValueError(f"no pause at {pause}: {lines[-3:]!r}")
        lines.pop()
    return proc.returncode, lines


def check(binary, pausing, evidence, kill_after):
    """A kill after `kill_after` acknowledgements. The writer may be anywhere
    past them, except at the last cut: one append is left there, so the pausing
    consumer holds it at that acknowledgement."""
    with fixture_directory(evidence) as work:
        if kill_after == FINAL - 1:
            pause = f"acked {kill_after}"
            code, lines = killed_writer(pausing, work, lambda read: read[-1:] == [f"paused {pause}"], pause)
        else:
            code, lines = killed_writer(binary, work,
                                        lambda read: sum(line.startswith("rev ") for line in read) >= kill_after)
        first = verify(binary, work)
        second = verify(binary, work)
        return judge_cut(kill_after, code, lines, first, second), first


def paused_cut(binary, evidence, point, revision):
    """One loop writer killed where `point` pauses it for `revision`."""
    with fixture_directory(evidence) as work:
        pause = f"{point} {revision}"
        code, lines = killed_writer(binary, work, lambda read: read[-1:] == [f"paused {pause}"], pause)
        return code, lines, verify(binary, work), verify(binary, work)


def link_after_rename(binary, evidence):
    """Only a kill between selection and acknowledgement shows the witness. The
    cut before the rename and the cut after the acknowledgement must not."""
    for point in PAUSED:
        code, lines, first, second = paused_cut(binary, evidence, point, 5)
        links = judge_paused(point, code, lines, first, second)
        print(f"paused cut {point} last_ack={len(lines)} reopened={first[0]} links={int(links)}")


def complete(binary, evidence):
    with fixture_directory(evidence) as work:
        proc = subprocess.run([binary, "loop", work], timeout=120, capture_output=True, text=True)
        if proc.stderr or not proc.stdout.endswith("\n"):
            raise ValueError(f"loop completion failed rc={proc.returncode} err={proc.stderr!r}")
        return judge_complete(proc.returncode, proc.stdout.splitlines(), verify(binary, work))


if __name__ == "__main__":
    binary = Path(sys.argv[1])
    evidence = Path(sys.argv[2])
    # The consumer built with RUNSTORE_CUT_PAUSE.
    pausing = Path(sys.argv[3])
    controls()
    # Deterministic ack-boundary kills spanning create (1), the seed
    # Reserve/Dispatch/Complete wave (3, 9), and the final pre-terminal
    # revision (30). Each reopen must land in [last_ack, last_ack+1]:
    # never below an acknowledged revision, never more than the single
    # in-flight successor past it.
    for kill_after in CUTS:
        last, (rev, term) = check(binary, pausing, evidence, kill_after)
        print(f"cut kill_after={kill_after} last_ack={last} reopened={rev} terminal={term}")
    link_after_rename(pausing, evidence)
    final = complete(binary, evidence)
    print(f"terminal rev={final}")
    print("cuts passed")
