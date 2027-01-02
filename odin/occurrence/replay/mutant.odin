package main

// Production decisions, or one defective stand-in selected at build time with
// -define:OCCURRENCE_MUTANT=NAME. The unmutated build forwards every call to
// the production occurrence procedures unchanged.
//
//   inclusive_upper        the search includes a tick at the observation second
//   reset_queue_cap        the queued count is reset before queue admission
//   split_source_per_tick  every tick sees an empty source, so no overlap or gap
//   accepted_rollback      the strictly later second rule is dropped
//   duplicate_insert       an exact retry is not found and inserts again
//   early_cursor_advance   acceptance moves the committed cursor before any ack

import occurrence ".."

MUTANT :: #config(OCCURRENCE_MUTANT, "")

evaluate_input :: proc(input: occurrence.Input) -> (occurrence.Evaluation, occurrence.Error) {
	in_ := input
	when MUTANT == "inclusive_upper" {
		if in_.observed.nanos == 0 {
			in_.observed.nanos = 1
		}
	}
	when MUTANT == "reset_queue_cap" {
		if in_.binding.policy == "queue" {
			in_.counts.queued = 0
		}
	}
	return occurrence.evaluate(in_)
}

decide_ledger :: proc(position: i64, d: occurrence.Decision, selected: i64, f: occurrence.Ledger_Facts) -> occurrence.Ledger_Verdict {
	facts := f
	when MUTANT == "split_source_per_tick" {
		facts.unsettled = false
		facts.position_held = false
		facts.cursor = position - 1
	}
	when MUTANT == "accepted_rollback" {
		facts.has_last = false
	}
	when MUTANT == "duplicate_insert" {
		if facts.key_found && facts.key_same {
			facts.key_found = false
		}
	}
	return occurrence.ledger_decide(position, d, selected, facts)
}

// The committed cursor after an accepted tick. Receipts alone move it.
cursor_after_accept :: proc(cursor, position: int) -> int {
	out := cursor
	when MUTANT == "early_cursor_advance" {
		out = position
	}
	return out
}
