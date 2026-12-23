package main

// The four seeded defects of the replay. A build without GRAPHDOC_MUTANT calls
// production unchanged.

import graphdoc ".."

MUTANT :: #config(GRAPHDOC_MUTANT, "")

// wrong_name, mixed_grant, bypass_admission, double_read or empty.
#assert(MUTANT == "" || MUTANT == "wrong_name" || MUTANT == "mixed_grant" || MUTANT == "bypass_admission" || MUTANT == "double_read")

decide_grant :: proc(has_file, has_runtime, has_store: bool) -> graphdoc.Grant {
	when MUTANT == "mixed_grant" {
		if has_file && has_runtime && has_store { return .Runtime }
	}
	return graphdoc.grant_decide(has_file, has_runtime, has_store)
}

submit_step :: proc(s: ^State, request: graphdoc.Request) -> (string, bool) {
	outcome, ok := submit_once(s, request)
	when MUTANT == "wrong_name" {
		// Fall back to the only operation when the name does not match.
		if ok && outcome == "selection" && s.wanted != "" {
			graphdoc.call_close(&s.call)
			profile := graphdoc.Grant.File if s.grant == "file" else graphdoc.Grant.Runtime
			if graphdoc.call_open(&s.call, target_of(s, profile), context.allocator) != .None { return "", false }
			unnamed := request
			unnamed.operation_name = nil
			return submit_once(s, unnamed)
		}
	}
	when MUTANT == "bypass_admission" {
		if ok && outcome == "rejected" && s.grant == "runtime" { _, _ = read_status(s, "/synthetic", 7) }
	}
	when MUTANT == "double_read" {
		if ok && outcome == "spent" && s.grant == "runtime" { _, _ = read_status(s, "/synthetic", 7) }
	}
	return outcome, ok
}
