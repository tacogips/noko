package main

// Targeted mutants. Each replaces one production decision call with a defective
// one. Replaying a correct trace through any of them must diverge.

import ev ".."

MUTANT :: #config(EVENTVALIDATION_MUTANT, "none")

#assert(
	MUTANT == "none" || MUTANT == "inverted_authority" || MUTANT == "early_lookup" || MUTANT == "skipped_last_rule" ||
	MUTANT == "miss_as_live" || MUTANT == "failure_as_miss" || MUTANT == "ignored_close" || MUTANT == "stale_diagnostics",
)

decide_load :: proc(r: ^Run, status: ev.Config_Status, rules: int) {
	chosen := status
	when MUTANT == "failure_as_miss" {
		if status == .Failed {chosen = .Rejected}
	}
	ev.load(&r.machine, chosen, rules)
	when MUTANT == "early_lookup" {
		if r.machine.phase == .Scoped {r.reads += 1}
	}
}

decide_authorize :: proc(r: ^Run, admitted: bool) -> bool {
	chosen := admitted
	when MUTANT == "inverted_authority" {
		chosen = !admitted
	}
	return ev.authorize(&r.machine, chosen)
}

decide_resolve :: proc(r: ^Run, ordinal: int, resolution: ev.Resolution) -> ev.Miss {
	chosen := resolution
	when MUTANT == "miss_as_live" {
		if resolution == .Absent {chosen = .Live}
	}
	when MUTANT == "skipped_last_rule" {
		if r.machine.phase == .Reading && ordinal == r.machine.rules - 1 {return .None}
	}
	return ev.resolve(&r.machine, ordinal, chosen)
}

decide_close :: proc(r: ^Run, ok: bool) {
	chosen := ok
	when MUTANT == "ignored_close" {
		chosen = true
	}
	ev.close(&r.machine, chosen)
}

decide_reset :: proc(r: ^Run) {
	ev.reset(&r.machine)
	r.reads, r.exit = 0, -1
	when MUTANT != "stale_diagnostics" {
		clear(&r.diags)
	}
}
