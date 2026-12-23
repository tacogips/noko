package main

// Targeted mutants. Each replaces one production decision with a defective
// one. Replaying a correct trace through any of them must diverge.

import evs ".."

MUTANT :: #config(EVENTSSERVE_MUTANT, "none")

#assert(
	MUTANT == "none" || MUTANT == "skipped_duplicate_check" || MUTANT == "uncounted_suppressed" ||
	MUTANT == "late_stop" || MUTANT == "admitted_mismatch",
)

decide_admit :: proc(envelope: evs.Envelope, source: string) -> evs.Admit {
	expected := source
	when MUTANT == "admitted_mismatch" {
		expected = envelope.source_id
	}
	return evs.admit_envelope(envelope, expected, 0)
}

decide_plan :: proc(keys: []evs.Key, key: evs.Key, mode: evs.Mode, read_only: bool) -> evs.Plan {
	seen := keys
	when MUTANT == "skipped_duplicate_check" {
		seen = keys[:0]
	}
	return evs.match_and_deduplicate(seen, key, mode, read_only)
}

decide_count :: proc(r: ^Run, step: evs.Step) {
	when MUTANT == "uncounted_suppressed" {
		if step != .Dispatch {return}
	}
	_ = evs.limit_step(&r.tracker)
	when MUTANT == "late_stop" {
		r.tracker.stopped = r.tracker.enabled && r.tracker.remaining < 0
	}
}
