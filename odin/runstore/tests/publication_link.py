"""Link publication.qnt witnesses to production replay evidence.

Each model witness is paired with the production fixture that exercises
the same boundary through public calls (or a killed consumer), and the
observable outcomes are asserted equal in model terms:

- before_rename_run: candidate staged+synced, crash before rename leaves
  the selected head unchanged with the candidate unpromoted (pubstage).
- after_rename_run: kill between selection and acknowledgement, at a pause
  only the second binary has; two rebuilds see one head past the last
  acknowledgement (cuts.py link_after_rename).
- acknowledged_run: a completed append acks the synchronized successor;
  reopening observes exactly it (race ack + pubcheck-style verify).
- stale_owner_run: a second owner cannot stage (contention Busy).
"""
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "runhost"))
from scratch import fixture_directory

ROOT = Path(__file__).resolve().parents[3]


def run_ok(args, **kw):
    proc = subprocess.run(args, capture_output=True, text=True, timeout=300, **kw)
    if proc.returncode or proc.stderr:
        raise ValueError(f"command failed {args[0]} rc={proc.returncode} err={proc.stderr!r} out={proc.stdout[-600:]!r}")
    return proc.stdout


def main():
    binary = Path(sys.argv[1]).resolve()
    evidence = Path(sys.argv[2])
    # The consumer built with RUNSTORE_CUT_PAUSE, for the after_rename cuts.
    pausing = Path(sys.argv[3]).resolve()

    witnesses = run_ok(["quint", "test", str(ROOT / "odin/runstore/publication.qnt"),
                        "--backend", "rust", "--match", "_run$"], cwd=ROOT)
    if "passing" not in witnesses:
        raise ValueError(f"publication witnesses missing: {witnesses[-300:]!r}")
    print("link witnesses quint-publication-passing")

    with fixture_directory(evidence) as work:
        out = run_ok([str(binary), "pubstage", work])
        if out.strip() != "staged 1":
            raise ValueError(f"pubstage mismatch {out!r}")
        out = run_ok([str(binary), "pubcheck", work])
        if out.strip() != "head 1 pending 1":
            raise ValueError(f"before-rename production mismatch {out!r}")
        print("link before_rename pubstage-head1-pending1")
        # The abandoned candidate must not block the next acknowledged
        # append, which cleans it up and publishes exactly revision 2.
        proc = subprocess.run([str(binary), "race", work], input=b"!!", capture_output=True, timeout=60)
        text = proc.stdout.decode()
        if proc.returncode or "ack 7 2 1 launches=0" not in text or proc.stderr:
            raise ValueError(f"acknowledged production mismatch rc={proc.returncode} out={text!r} err={proc.stderr!r}")
        print("link acknowledged race-ack-rev2")

    cuts = run_ok([sys.executable, "-B", str(ROOT / "odin/runstore/tests/cuts.py"), str(binary), str(evidence),
                   str(pausing)], cwd=ROOT)
    lines = cuts.splitlines()
    if "cuts passed" not in lines or "terminal rev=31" not in lines:
        raise ValueError(f"general cuts mismatch {cuts!r}")
    for want in ("paused cut selected last_ack=4 reopened=5 links=1",
                 "paused cut staged last_ack=4 reopened=4 links=0",
                 "paused cut acked last_ack=5 reopened=5 links=0"):
        if want not in lines:
            raise ValueError(f"after-rename production mismatch {cuts!r}")
    print("link after_rename paused-selected-head1-ack0")

    contention = run_ok([sys.executable, "-B", str(ROOT / "odin/runstore/tests/contention.py"), str(binary), str(evidence)], cwd=ROOT)
    if "busy=1 committed=1" not in contention:
        raise ValueError(f"stale-owner production mismatch {contention!r}")
    print("link stale_owner contention-busy1-committed1")

    allocfail = run_ok([str(binary), "allocfail", str(evidence)])
    if allocfail.strip() != "allocfail first_ok 2 leaks= 0 bad= 0":
        raise ValueError(f"allocfail mismatch {allocfail!r}")
    print("link allocfail tracking-clean")

    print("publication linked")


if __name__ == "__main__":
    main()
