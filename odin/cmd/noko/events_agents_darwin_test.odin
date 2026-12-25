#+build darwin
#+test
package main

// Grant refusals and slot bounds of events that start agent workflows.

import "core:testing"

@(test)
agent_grant_refusals_open_nothing :: proc(t: ^testing.T) {
	// Refused while parsing argv, before any storage or socket access.
	testing.expect_value(t, events_emit_serve_main({"serve", "--claude", "/bin/claude"}), 2)
	testing.expect_value(t, events_emit_serve_main({"serve", "--authorize-launch", "--claude", "/bin/claude"}), 2)
	testing.expect_value(t, events_emit_serve_main({
		"emit", "hook", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h",
		"--max-agent-sandbox", "full",
	}), 2)
}

@(test)
agent_slots_are_bounded :: proc(t: ^testing.T) {
	agents: Ees_Agents
	testing.expect_value(t, ees_agents_free(&agents), 0)
	testing.expect_value(t, ees_agents_active(&agents), 0)
	for i in 0 ..< len(agents.slots) {
		agents.slots[i] = {pid = i32(100 + i), run_id = u64(i + 1)}
	}
	testing.expect_value(t, len(agents.slots), 4)
	testing.expect_value(t, ees_agents_free(&agents), -1)
	testing.expect_value(t, ees_agents_active(&agents), 4)
	agents.slots[2] = {}
	testing.expect_value(t, ees_agents_free(&agents), 2)
	testing.expect_value(t, ees_agents_active(&agents), 3)
}
