package main

// Add one pending proposal to a private fixture root through the production
// store. usage: seed ROOT PROPOSAL_ID CREATED_AT

import "core:os"
import "core:strconv"
import store "../../../odin/workboard/store"

main :: proc() {
	if len(os.args) != 4 {
		os.exit(2)
	}
	created, ok := strconv.parse_i64(os.args[3])
	if !ok {
		os.exit(2)
	}
	if store.proposal_seed_store(os.args[1], os.args[2], "drone-fixture", "digest-fixture", "{}", created, "local") != .None {
		os.exit(1)
	}
}
