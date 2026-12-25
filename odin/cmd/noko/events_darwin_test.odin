#+test
#+build darwin
package main

import "core:testing"

// Routing only. Every case stops at argument handling, before any storage.

@(test)
events_routing_keeps_the_ledger_leaves :: proc(t: ^testing.T) {
	testing.expect_value(t, events_main({"receive", "--event", "emit"}), 2)
	testing.expect_value(t, events_main({"emit"}), 2)
	testing.expect_value(t, events_main({"serve", "--limit", "0"}), 2)
}
