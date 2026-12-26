#+build darwin
#+test
package main

// Grant refusals and slot bounds of events that start agent workflows.

import "core:strings"
import "core:testing"
import evs "../../eventsserve"
import runhome "../../runhome"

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

	full_log_keeps_room_for_the_correction(t)
	failed_correction_keeps_the_dispatch(t)
}

// The dispatch and its correction fit before an agent is started.
@(private = "file")
full_log_keeps_room_for_the_correction :: proc(t: ^testing.T) {
	box: Ees_Box
	if !ees_box_open(t, &box) {
		return
	}
	defer ees_box_close(&box)
	box.faults = {dispatch = true, launch = true}
	testing.expect_value(t, ees_box_emit(&box, "e1").done, Ees_Done.Ok)
	testing.expect_value(t, box.faults.spawned, 1)
	lines := ees_box_log(&box)
	testing.expect_value(t, strings.count(lines, "\n"), 2)
	// The session of this run is one digit and room is asked for the longest.
	room := len(lines) + runhome.MAX_NAME - 1

	ees_box_write(t, &box, EES_MAX_LOG - room + 1, "")
	testing.expect_value(t, ees_box_emit(&box, "e2").done, Ees_Done.Full)
	testing.expect_value(t, box.faults.spawned, 1)
	testing.expect_value(t, ees_box_size(&box), EES_MAX_LOG - room + 1)

	ees_box_write(t, &box, EES_MAX_LOG - room, "")
	shot := ees_box_emit(&box, "e2")
	testing.expect_value(t, shot.done, Ees_Done.Ok)
	testing.expect_value(t, shot.outcome[0], evs.Outcome.Failed)
	testing.expect_value(t, box.faults.spawned, 2)
	testing.expect(t, ees_box_size(&box) <= EES_MAX_LOG)
	repeat := ees_box_emit(&box, "e2")
	testing.expect(t, repeat.done == .Ok && repeat.duplicate[0])
	testing.expect_value(t, repeat.outcome[0], evs.Outcome.Failed)
	testing.expect_value(t, box.faults.spawned, 2)
}

@(private = "file")
failed_correction_keeps_the_dispatch :: proc(t: ^testing.T) {
	box: Ees_Box
	if !ees_box_open(t, &box) {
		return
	}
	defer ees_box_close(&box)
	// The second append is the correction.
	box.faults = {dispatch = true, launch = true, fail_append = 2, short = 10, error = .ENOSPC}
	testing.expect_value(t, ees_box_emit(&box, "e1").done, Ees_Done.Uncorrected)
	testing.expect_value(t, strings.count(ees_box_log(&box), "\n"), 1)
	repeat := ees_box_emit(&box, "e1")
	testing.expect(t, repeat.done == .Ok && repeat.duplicate[0])
	testing.expect_value(t, repeat.outcome[0], evs.Outcome.Dispatched)
	testing.expect_value(t, box.faults.spawned, 1)

	// A dispatch that is not confirmed durable starts no agent.
	box.faults = {dispatch = true, launch = true, fail_append = 1, sync = true}
	testing.expect_value(t, ees_box_emit(&box, "e2").done, Ees_Done.Uncertain)
	testing.expect(t, box.faults.failed_syncs == 1 && box.faults.write_errors == 0 && box.faults.cuts == 0)
	testing.expect_value(t, box.faults.spawned, 0)
	testing.expect_value(t, strings.count(ees_box_log(&box), "\n"), 2)
	box.faults = {dispatch = true, launch = true}
	again := ees_box_emit(&box, "e2")
	testing.expect(t, again.done == .Ok && again.duplicate[0])
	testing.expect_value(t, box.faults.spawned, 0)

	// The correction is cut but the cut is not synced. The dispatch stays whole.
	box.faults = {dispatch = true, launch = true, fail_append = 2, short = 10, error = .ENOSPC, sync = true}
	testing.expect_value(t, ees_box_emit(&box, "e3").done, Ees_Done.Cut_Unconfirmed)
	testing.expect(t, box.faults.short_writes == 1 && box.faults.write_errors == 1)
	testing.expect(t, box.faults.cuts == 1 && box.faults.failed_syncs == 1)
	testing.expect_value(t, box.faults.spawned, 1)
	testing.expect_value(t, strings.count(ees_box_log(&box), "\n"), 3)
	testing.expect(t, strings.has_suffix(ees_box_log(&box), "\n"))
	box.faults = {dispatch = true, launch = true}
	third := ees_box_emit(&box, "e3")
	testing.expect(t, third.done == .Ok && third.duplicate[0])
	testing.expect_value(t, third.outcome[0], evs.Outcome.Dispatched)
	testing.expect_value(t, box.faults.spawned, 0)
}
