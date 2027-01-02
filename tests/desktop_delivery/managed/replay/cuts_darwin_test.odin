#+build darwin
package main

import "core:testing"
import jobs "../../../../odin/desktopjobs"

@(test)
generation_replay_validates_packet_and_native_cuts :: proc(t: ^testing.T) {
	events: [MAX_ROWS]Event
	testing.expect_value(t, decode_packet("000000010000", &events), 2)
	testing.expect_value(t, events[1], Event{.Install, 0, 0})
	bad_packets := [?]string{
		"000000", "00000001000", "00000001000A", "010000000000",
		"000000000000", "000000ff0000", "000000030104", "000000050b00",
	}
	for packet in bad_packets {
		testing.expectf(t, decode_packet(packet, &events) == 0, "accepted malformed packet %q", packet)
	}
	r: Replay
	row := 0
	if !idle_inventory_prefix(t, &r, &row, 1, false) {return}
	idle_illegal := [?]Event{
		{.Install, 0, 0}, {.Disturb, 34, 0}, {.Disturb, 37, 0},
		{.Reconcile, 1, 0}, {.Join, 1, 0}, {.Observe_Start, 0, 0},
	}
	for event in idle_illegal {
		testing.expectf(t, apply_full(&r, event, row, sample_idle).invalid, "accepted illegal cut %v", event)
		row += 1
	}
	testing.expect_value(t, r.installed, 1)
	testing.expect_value(t, r.drift, 0)
	if !expect_full(t, &r, &row, {.Approve, 1, 1}, {.Approved, .None}) {return}
	held_illegal := [?]Event{{.Challenge, 0, 0}, {.Exec, 0, 31}, {.Approve_Unreviewed, 1, 1}}
	for event in held_illegal {
		testing.expectf(t, apply_full(&r, event, row, sample_idle).invalid, "accepted illegal cut %v", event)
		row += 1
	}
	testing.expect_value(t, r.effects, Effects{})
	expect_full(t, &r, &row, {.Exec, 0, 0}, {.Accepted, .None})
}

@(test)
generation_replay_full_preserves_drift_across_pending_publication :: proc(t: ^testing.T) {
	r: Replay
	row := 0
	if !idle_inventory_prefix(t, &r, &row, 1, false) ||
	   !expect_full(t, &r, &row, {.Approve, 1, 1}, {.Approved, .None}) ||
	   !expect_full(t, &r, &row, {.Exec, 0, 0}, {.Accepted, .None}) ||
	   !expect_full(t, &r, &row, {.Challenge, 0, 0}, {.Accepted, .None}) ||
	   !expect_full(t, &r, &row, {.Elect, 0, 0}, {.Accepted, .None}) ||
	   !expect_full(t, &r, &row, {.First_Sibling, 0, 0}, {.Accepted, .None}) ||
	   !expect_full(t, &r, &row, {.Before_Selection, 2, 0}, {.Accepted, .None}) {return}
	out := apply_full(&r, {.Disturb, 27, 0}, row, sample_idle)
	row += 1
	testing.expect(t, out.changed && out.observed == 27)
	out = apply_full(&r, {.Restore_Names, 27, 0}, row, sample_idle)
	row += 1
	testing.expect(t, out.changed && out.observed == 28 && r.physical.cli == r.baseline.cli.image)
	testing.expect(t, r.physical.names.cli_held.metadata != r.baseline.cli.file.metadata)
	out = apply_full(&r, {.Enqueue, 0, 0}, row, sample_idle)
	row += 1
	testing.expect_value(t, out.result, jobs.Generation_Result{.Accepted, .None})
	testing.expect_value(t, out.observed, 0)
	testing.expect_value(t, r.drift, 28)
	testing.expect(t, .Reservation not_in r.effects && .Pending in r.effects)
	if !expect_full(t, &r, &row, {.Drain, 0, 0}, {.Stopping, .None}) ||
	   !expect_full(t, &r, &row, {.Before_Slot, 0, 0}, {.Refused, .Custody}) {return}
	testing.expect(t, jobs.generation_view(&r.guard).fenced && .Slot not_in r.effects)
	expect_full(t, &r, &row, {.Join, 1, 0}, {.Reconcile_Required, .CLI_Metadata})
}
