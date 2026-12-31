"""Transcribe the audited Accounting.lean theorem suffix into decimal JSONL.

The coordinator must first bind a successful proof log to the Accounting.lean
digest, then bind this reader, the case inventory and the new JSONL to that
evidence. This module only reads literal declarations and creates a fixture.
"""

import argparse
import json
from pathlib import Path
import re


CASE_IDS = (
    "meter_repeat",
    "meter_missing_last",
    "meter_missing_replaced",
    "meter_empty_id",
    "meter_saturated_two_attempts",
    "meter_prior_cost_preferred",
    "meter_fallback_absent",
    "meter_fallback_null",
    "meter_fallback_empty",
    "meter_unsettled_fallback",
    "meter_invalid_cost_source",
    "meter_suspended_missing_time",
    "meter_unbound_outcome",
    "headroom_fit",
    "headroom_version_one_short",
    "headroom_fence_one_short",
    "headroom_maximum",
    "headroom_negative",
    "admit_exhausted_missing",
    "admit_missing",
    "attempt_zero",
    "attempt_below",
    "attempt_unknown_exact",
    "attempt_unknown_below",
    "attempt_retry_saturates",
    "attempt_retry_exact",
    "attempt_successful_no_charge",
    "attempt_disabled",
    "history_candidate_empty",
    "history_candidate_missing",
    "history_report_empty",
    "history_separate_gates",
    "history_new_identity",
    "history_accept_reset",
    "history_unknown_then_proven",
    "history_unknown_then_accept",
    "history_accept_last",
    "history_reject_last",
    "history_corrupt",
    "clear_latest",
    "clear_stale",
    "clear_duplicate",
    "clear_step_mismatch",
    "clear_fresh_missing_output",
    "clear_historical_output",
    "projection_commit",
    "projection_rollback",
    "projection_denied",
    "proposals_bound_partition",
    "proposals_unbound_lower_bound",
    "history_first_candidate_round_zero",
    "history_other_gate_accepted_round_zero",
    "history_accepted_round_zero",
    "history_unknown_round_zero",
    "history_other_gate_unknown_round_zero",
    "history_unknown_then_exact_rounds",
    "history_accept_clears_incomplete",
    "history_empty_rerun_round_zero",
    "history_empty_report_round_zero",
    "history_empty_human_round_zero",
)
MARKER = b"-- taskproof vectors\n"
NAT = rb"(?:0|[1-9][0-9]*)"
ARRAY = NAT + rb"(?:, " + NAT + rb")*"
ROW = re.compile(
    rb"theorem vector_([a-z][a-z0-9_]*) : observe \[(" + ARRAY
    + rb")\] = some \[(" + ARRAY + rb")\] := by decide\n"
)


def read_vectors(source):
    lines = source.splitlines(keepends=True)
    if lines.count(MARKER) != 1:
        raise ValueError("expected one standalone taskproof vector marker")
    suffix = lines[lines.index(MARKER) + 1:]
    vectors = []
    rebuilt = []
    for line in suffix:
        match = ROW.fullmatch(line)
        if match is None:
            raise ValueError("invalid theorem in taskproof vector suffix")
        case, args, result = (field.decode("ascii") for field in match.groups())
        vector = {"id": case, "input": args.split(", "), "output": result.split(", ")}
        rebuilt.append(
            ("theorem vector_" + case + " : observe ["
             + ", ".join(vector["input"]) + "] = some ["
             + ", ".join(vector["output"]) + "] := by decide\n").encode("ascii")
        )
        vectors.append(vector)
    if tuple(vector["id"] for vector in vectors) != CASE_IDS:
        raise ValueError("taskproof vector inventory differs from the reviewed case list")
    if b"".join(suffix) != b"".join(rebuilt):
        raise ValueError("taskproof theorem suffix failed byte-for-byte reconstruction")
    return vectors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        vectors = read_vectors(args.source.read_bytes())
        product = b"".join(
            (json.dumps(row, separators=(",", ":")) + "\n").encode("ascii")
            for row in vectors
        )
        with args.output.open("xb") as output:
            if output.write(product) != len(product):
                raise OSError("short taskproof fixture write")
    except (OSError, ValueError) as error:
        parser.exit(2, f"taskproof vectors: {error}\n")


if __name__ == "__main__":
    main()
