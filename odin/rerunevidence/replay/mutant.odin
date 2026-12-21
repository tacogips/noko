package main

// Production decisions, or one defective stand-in selected at build time with
// -define:RE_MUTANT=NAME. The unmutated build leaves every input unchanged and
// forwards to the production rerunevidence procedures.
//
//   stale_fallback   a newer non success attempt is dropped when an older success exists
//   reversed_slots   the carried origins are returned in reverse slot order
//   reused_delivery  the second delivery reuses the identity of the first
//   charged_import   an import record is counted as a dispatch
//   duplicate_issue  a second issue is allowed while a ticket is still out

import re ".."

mutant_history :: proc(history: []re.Attempt, scratch: []re.Attempt) -> []re.Attempt {
	out := history
	when MUTANT == "stale_fallback" {
		n := 0
		for a, i in history {
			shadowed := false
			if a.outcome != .Success {
				for p in history[:i] {
					if re.same_instance(p.instance, a.instance) && p.outcome == .Success {
						shadowed = true
					}
				}
			}
			if !shadowed {
				scratch[n] = a
				n += 1
			}
		}
		out = scratch[:n]
	}
	return out
}

mutant_origins :: proc(origins: []re.Origin) {
	when MUTANT == "reversed_slots" {
		if len(origins) == 2 {
			origins[0], origins[1] = origins[1], origins[0]
			origins[0].slot, origins[1].slot = 0, 1
		}
	}
}

mutant_deliveries :: proc(ds: []re.Delivery) {
	when MUTANT == "reused_delivery" {
		if len(ds) == 2 {
			ds[1].slot = ds[0].slot
		}
	}
}

mutant_kind :: proc(kind: re.Record_Kind) -> re.Record_Kind {
	out := kind
	when MUTANT == "charged_import" {
		if kind == .Import {
			out = .Dispatch
		}
	}
	return out
}

mutant_duplicate_issue :: proc() -> bool {
	out := false
	when MUTANT == "duplicate_issue" {
		out = true
	}
	return out
}
