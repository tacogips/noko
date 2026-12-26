"""Link publication.qnt witnesses to production replay evidence.

Usage: python -B odin/runstore/tests/publication_link.py CONSUMER EVIDENCE \
           WITNESS_LOG CUTS_LOG CONTENTION_LOG

WITNESS_LOG is the output of the `quint test` of the witness runs that check.py
made, CUTS_LOG the whole output, stderr included, of its cuts.py run of the same
mode and CONTENTION_LOG that of its contention.py run. All three are judged here
and none is repeated. Each model witness is paired
with the production fixture that exercises the same boundary through public
calls (or a killed consumer), and the observable outcomes are asserted equal in
model terms:

- before_rename_run: candidate staged+synced, crash before rename leaves
  the selected head unchanged with the candidate unpromoted (pubstage).
- after_rename_run: kill between selection and acknowledgement, at a pause
  only the second binary has; two rebuilds see one head past the last
  acknowledgement (cuts.py link_after_rename).
- acknowledged_run: a completed append acks the synchronized successor, and
  once that writer has exited a fresh inspect of the same root observes it.
- stale_owner_run: a second owner cannot stage (contention Busy).
"""
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "runhost"))
from scratch import fixture_directory
import contention
import cuts

# The whole output of this script when every link holds, in order.
LINKS = ("link witnesses quint-publication-passing",
         "link before_rename pubstage-head1-pending1",
         "link acknowledged race-ack-rev2",
         "link after_rename paused-selected-head1-ack0",
         "link stale_owner contention-busy1-committed1",
         "link allocfail tracking-clean",
         "publication linked")
# publication.qnt names each run <witness>_run.
WITNESSES = ("before_rename", "after_rename", "stale_owner", "acknowledged", "stale_revision", "three_revisions")
# The race writer alone on the root, and the inspection after it.
ACKNOWLEDGED = "ready\nresolved 7 2 launches=0\nack 7 2 1 launches=0\n"
INSPECTED = "reserved 7 2 1 launches=0\n"
# What follows the free cuts' rows in a cuts.py log, and nothing else may.
CUTS_END = ["paused cut selected last_ack=4 reopened=5 links=1",
            "paused cut staged last_ack=4 reopened=4 links=0",
            "paused cut acked last_ack=5 reopened=5 links=0",
            "terminal rev=31", "cuts passed", ""]
CUT_ROW = re.compile(r"cut kill_after=(\d+) last_ack=([1-9]\d*) reopened=([1-9]\d*) terminal=([01])")


def witnessed(output):
    """Require one passed result with a trial for every witness run, no other
    result, and the one total that counts them."""
    lines = re.sub(r"\x1b\[[0-9;]*m", "", output).split("\n")
    results = [match for line in lines if (match := re.fullmatch(r"\s*ok (\S+) passed ([1-9]\d*) test\(s\)", line))]
    names = sorted(match[1] for match in results)
    if names != sorted(name + "_run" for name in WITNESSES):
        raise ValueError(f"publication witnesses passed: {names}")
    totals = [line for line in lines if re.search(r"\d+ passing\b", line)]
    if len(totals) != 1 or not re.fullmatch(r"\s*%d passing( \(\d+ms\))?" % len(WITNESSES), totals[0]):
        raise ValueError(f"publication witness totals: {totals}")
    if any(re.search(r"\bfailed\b|\d+ ignored\b", line) for line in lines):
        raise ValueError("a publication witness failed or was ignored")


def cut_evidence(output):
    """The complete log of one cuts.py run: one row for each cut in order with
    acknowledgements and reopen in bounds, the three paused rows, the completion
    and the verdict. A further line, on either stream, is refused."""
    lines = output.split("\n")
    if lines[len(cuts.CUTS):] != CUTS_END:
        raise ValueError(f"cuts evidence: {lines}")
    for kill_after, line in zip(cuts.CUTS, lines):
        row = CUT_ROW.fullmatch(line)
        if row is None:
            raise ValueError(f"cuts evidence: not a cut row {line!r}")
        cut, last, revision, terminal = map(int, row.groups())
        exact = kill_after == cuts.FINAL - 1
        if (cut != kill_after or not kill_after <= last <= cuts.FINAL or (exact and last != kill_after) or
                not last <= revision <= min(last + 1, cuts.FINAL) or terminal != (revision == cuts.FINAL)):
            raise ValueError(f"cuts evidence: the cut at {kill_after} reports {line!r}")


def acknowledged(status, output, errors, inspected):
    """The writer's whole transcript and the inspection made after it exited."""
    if status or errors or output != ACKNOWLEDGED or inspected != INSPECTED:
        raise ValueError(f"acknowledged production mismatch rc={status} out={output!r} "
                         f"err={errors!r} inspect={inspected!r}")


def transcript(output):
    """Require every link of LINKS once and in order, and nothing else. The
    caller refuses a nonzero exit before it reads the output."""
    if output != "".join(line + "\n" for line in LINKS):
        raise ValueError(f"publication link transcript: {output!r}")


def controls():
    def refused(judge, *args):
        try:
            judge(*args)
        except ValueError:
            return
        raise ValueError(f"{judge.__name__} accepted {args!r}")

    linked = "".join(line + "\n" for line in LINKS)
    transcript(linked)
    lines = linked.splitlines(keepends=True)
    for bad in ("", "publication linked\n", linked[:-1], linked + lines[0], "".join(lines[:-1]),
                "".join(lines[1:]), "".join(reversed(lines)), linked + "a warning\n"):
        refused(transcript, bad)

    def result(name, trials=1):
        return f"    \x1b[32mok\x1b[39m {name}_run passed {trials} test(s)\n"

    total = "\n  \x1b[32m6 passing\x1b[39m\x1b[90m (12ms)\x1b[39m\n"
    good = "  publication\n" + "".join(map(result, reversed(WITNESSES))) + total
    witnessed(good)
    for bad in (good.replace("stale_owner_run", "renamed_run"),
                good.replace("stale_revision_run", "stale_owner_run"),
                good.replace(result("acknowledged"), result("acknowledged", 0)),
                good.replace(result("acknowledged"), ""),
                good + "  6 passing\n", good + "  5 passing\n", good + "  1 failed\n",
                good.replace(total, "")):
        refused(witnessed, bad)
    acknowledged(0, ACKNOWLEDGED, "", INSPECTED)
    for output, inspected in ((ACKNOWLEDGED + "ack 7 2 1 launches=0\n", INSPECTED),
                              ("ack 7 2 1 launches=0\n", INSPECTED),
                              (ACKNOWLEDGED, ""), (ACKNOWLEDGED, "reserved 7 1 0 launches=0\n"),
                              (ACKNOWLEDGED, INSPECTED + INSPECTED)):
        refused(acknowledged, 0, output, "", inspected)
    refused(acknowledged, 1, ACKNOWLEDGED, "", INSPECTED)

    def row(cut, last, revision, terminal=0):
        return f"cut kill_after={cut} last_ack={last} reopened={revision} terminal={terminal}\n"

    rows = row(1, 1, 2) + row(3, 4, 5) + row(9, 9, 9) + row(30, 30, 31, 1)
    end = "\n".join(CUTS_END)
    cut_evidence(rows + end)
    for bad in (rows.replace(row(3, 4, 5), "") + end,
                rows.replace(row(9, 9, 9), row(9, 9, 9) * 2) + end,
                rows.replace(row(3, 4, 5), row(3, 4, 5) + row(3, 3, 3)) + end,
                rows.replace(row(9, 9, 9), row(3, 9, 9)) + end,
                rows.replace(row(9, 9, 9), row(9, 8, 9)) + end,
                rows.replace(row(9, 9, 9), row(9, 9, 11)) + end,
                rows.replace(row(9, 9, 9), row(9, 9, 9, 1)) + end,
                rows.replace(row(30, 30, 31, 1), row(30, 31, 31, 1)) + end,
                rows + end[:-1], rows + end.replace("cuts passed\n", ""),
                rows + end.replace("links=1", "links=0"), rows + end.replace("rev=31", "rev=30"),
                rows + end + "a warning\n", "a warning\n" + rows + end):
        refused(cut_evidence, bad)


def run_ok(args, **kw):
    proc = subprocess.run(args, capture_output=True, text=True, timeout=300, **kw)
    if proc.returncode or proc.stderr:
        raise ValueError(f"command failed {args[0]} rc={proc.returncode} err={proc.stderr!r} out={proc.stdout[-600:]!r}")
    return proc.stdout


def main():
    binary = Path(sys.argv[1]).resolve()
    evidence = Path(sys.argv[2])

    controls()
    witnessed(Path(sys.argv[3]).read_text())
    print(LINKS[0])

    with fixture_directory(evidence) as work:
        out = run_ok([str(binary), "pubstage", work])
        if out.strip() != "staged 1":
            raise ValueError(f"pubstage mismatch {out!r}")
        out = run_ok([str(binary), "pubcheck", work])
        if out.strip() != "head 1 pending 1":
            raise ValueError(f"before-rename production mismatch {out!r}")
        print(LINKS[1])
        # The abandoned candidate must not block the next acknowledged
        # append, which cleans it up and publishes exactly revision 2.
        proc = subprocess.run([str(binary), "race", work], input=b"!!", capture_output=True, timeout=60)
        # The writer has exited: a fresh process opens the same root.
        acknowledged(proc.returncode, proc.stdout.decode(), proc.stderr.decode(),
                     run_ok([str(binary), "inspect", work]))
        print(LINKS[2])

    cut_evidence(Path(sys.argv[4]).read_text())
    print(LINKS[3])

    contention.judged(Path(sys.argv[5]).read_text())
    print(LINKS[4])

    allocfail = run_ok([str(binary), "allocfail", str(evidence)])
    if allocfail.strip() != "allocfail first_ok 2 leaks= 0 bad= 0":
        raise ValueError(f"allocfail mismatch {allocfail!r}")
    print(LINKS[5])

    print(LINKS[6])


if __name__ == "__main__":
    main()
