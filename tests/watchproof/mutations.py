#!/usr/bin/env python3
"""Apply one watchproof mutation in a coordinator-owned isolated source copy."""

import argparse
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

# PATH, single original anchor, replacement, consumer, first expected mismatch.
CONTROLS = {
    "epoch-generation": (
        "odin/runprogress/evidence.odin",
        "\tif ev.generation != b.generation {return {}, .Stale_Generation}\n",
        "",
        "Epoch_ingress_run.itf.json",
        "Output status expected Stale_Generation got Progress",
    ),
    "epoch-heartbeat": (
        "odin/recovery/engine.odin",
        "\t// A heartbeat proves liveness only. No progress, grace or allowance moves.\n\ta.last_heartbeat_ms = now",
        "\t// Record both heartbeat and progress.\n\ta.last_heartbeat_ms, a.last_progress_ms = now, now",
        "runhost.watchproof_window_join_uses_selected_nudge_room",
        "Epoch timer last_progress_ms",
    ),
    "answer-take": (
        "odin/runhost/attempt_watch_live_darwin.odin",
        "if m.revoked || m.taken || m.result != .None || m.command.ordinal == 0 ||",
        "if m.revoked || m.result != .None || m.command.ordinal == 0 ||",
        "runhost.watchproof_answer_requires_one_definite_transport_receipt",
        "Answer command take",
    ),
    "replace-join": (
        "odin/recovery/engine.odin",
        "if t.key != req.key || !t.exited || !t.joined || !t.retired || !safe {",
        "if t.key != req.key || !t.exited || !t.retired || !safe {",
        "runhost.watchproof_replace_rejects_unjoined_and_uncharged",
        "Replace confirmation joined",
    ),
    "replace-debit": (
        "odin/runprogress/attempt_watch_budget.odin",
        "\tcase .Rerun, .Handover: next.replacements += 1",
        "\tcase .Rerun, .Handover: next.replacements += 0",
        "runhost.watchproof_replace_rejects_unjoined_and_uncharged",
        "Replace selected R",
    ),
    "join-nudge-room": (
        "odin/runprogress/attempt_watch_budget.odin",
        "used := u64(current.issued) + u64(current.nudges) + u64(current.replacements)",
        "used := u64(current.issued) + (0 if kind == .Issue else u64(current.nudges)) + u64(current.replacements)",
        "runhost.watchproof_window_join_uses_selected_nudge_room",
        "Join claim selected cause, issued and joined",
    ),
    "pair-double-retire": (
        "odin/runhost/attempt_watch_fold_darwin.odin",
        "if !watch_totals_add(&f.retired, rc.inspect(&line.engine).totals) {return false}",
        "if !watch_totals_add(&f.retired, rc.inspect(&line.engine).totals) ||\n"
        "\t\t\t\t   !watch_totals_add(&f.retired, rc.inspect(&line.engine).totals) {return false}",
        "runhost.watchproof_window_join_uses_selected_nudge_room",
        "Pair closure units",
    ),
    "replace-unbilled-row": (
        "odin/runhost/attempt_watch_fold_darwin.odin",
        "if !valid || (c.charge == 1) != (debit != .None) {return false}",
        "if !valid {return false}",
        "runhost.watchproof_replace_rejects_unjoined_and_uncharged",
        "Replace fold charge-stripped delta",
    ),
}


def apply(name: str, root: Path):
    if not check_modes.controls():
        raise ValueError("watchproof mutations require controls")
    path, before, after, consumer, mismatch = CONTROLS[name]
    root = root.resolve(strict=True)
    checkout = Path(__file__).resolve().parents[2]
    if root == checkout:
        raise ValueError("mutation requires a separate source copy")
    source = root / path
    if source.resolve(strict=True) != source:
        raise ValueError(f"mutation target contains a symbolic link: {source}")
    if source.stat().st_nlink != 1:
        raise ValueError(f"mutation target is hard-linked: {source}")
    original = source.read_bytes()
    anchor = before.encode()
    if original.count(anchor) != 1:
        raise ValueError(f"expected exactly one original anchor: {source}")
    source.write_bytes(original.replace(anchor, after.encode(), 1))
    return {"control": name, "source": path, "consumer": consumer, "firstMismatch": mismatch}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("control", choices=CONTROLS)
    parser.add_argument("source_copy", type=Path)
    args = parser.parse_args()
    print(json.dumps(apply(args.control, args.source_copy)))


if __name__ == "__main__":
    main()
