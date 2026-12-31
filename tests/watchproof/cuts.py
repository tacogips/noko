#!/usr/bin/env python3
"""Check selected watch prefixes with the existing offline peer and cut driver."""

import argparse
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "attempt_watch"))
from native import Case, check_denial, require


def nudge_cut(root, cli, driver, point, op, occurrence, nudges):
    case = Case(root, point, "nudge")
    snapshots = []

    def at_barrier():
        rc, view = case.run(cli, "status", "barrier-status")
        require(rc == 0 and view["terminal"] is None, f"{point}: no running prefix at barrier")
        require(view["watch"]["nudges"] == str(nudges), f"{point}: incorrect selected charge at barrier")
        require(len(case.milestones("started")) == 1, f"{point}: missing physical start")
        require(not case.milestones("steered"), f"{point}: command reached peer before cut")
        snapshots.append(view)

    case.at_cut(driver, point, op, occurrence, before_reply=at_barrier)
    case.check_exits(1)
    require(not case.milestones("steered"), f"{point}: command reached peer")
    for attempt in range(2):
        rc, observed = case.run(cli, "status", f"pre-recovery-{attempt}")
        require(rc == 0 and observed["digest"] == snapshots[0]["digest"] and
                observed["watch"] == snapshots[0]["watch"], f"{point}: durable prefix changed after process death")

    rc, frozen = case.run(cli, "resume", "recover", grant=True)
    require(frozen["watch"]["nudges"] == str(nudges), f"{point}: recover altered selected nudge charge")
    check_denial(case, cli, rc, frozen, "ambiguous")
    require(not case.milestones("steered"), f"{point}: reopen sent a command")
    return snapshots[0]["revision"]


def joined_cut(root, cli, driver):
    case = Case(root, "joined-before-replacement", "rerun")

    def at_join_barrier():
        require(len(case.milestones("interrupted")) == 1, "missing independent interrupt receipt")
        case.check_exits(1)

    case.at_cut(driver, "watch_after_join", "-", 1, before_reply=at_join_barrier)
    rc, frozen = case.run(cli, "resume", "recover", grant=True)
    check_denial(case, cli, rc, frozen, "ambiguous")
    require(not case.milestones("fresh-successor"), "recovery granted an unselected replacement")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", type=Path, required=True)
    parser.add_argument("--driver", type=Path, required=True)
    parser.add_argument("--scratch", type=Path, required=True)
    args = parser.parse_args()
    cli, driver, scratch = (p.resolve(strict=True) for p in (args.cli, args.driver, args.scratch))
    with tempfile.TemporaryDirectory(prefix="watchproof-cuts-", dir=scratch) as directory:
        root = Path(directory)
        predecessor = nudge_cut(root, cli, driver, "watch_delta_synced", "watch_meta", 3, 0)
        successor = nudge_cut(root, cli, driver, "watch_before_send", "-", 1, 1)
        require(int(successor) == int(predecessor) + 1, "nudge did not select exactly one revision")
        joined_cut(root, cli, driver)


if __name__ == "__main__":
    main()
