#+build darwin
package main

import "core:testing"
import jobs "../../../../odin/desktopjobs"

@(test)
generation_replay_refuses_changed_challenge_reply :: proc(t: ^testing.T) {
	r: Replay
	testing.expect_value(t, apply(&r, {.Install, 0, 0}, 1).result.decision, .Accepted)
	testing.expect_value(t, apply(&r, {.Approve, 1, 1}, 2).result.decision, .Approved)
	testing.expect_value(t, apply(&r, {.Exec, 0, 0}, 3).result.decision, .Accepted)
	before := r.effects
	event := Event{.Challenge, 0, 15}
	testing.expect(t, valid_event(event))
	testing.expect(t, !valid_event({.Challenge, 1, 15}))
	testing.expect(t, !valid_event({.Challenge, 0, 44}))
	testing.expect(t, !valid_event({Op(255), 0, 0}))
	testing.expect_value(t, apply(&r, event, 4).result, jobs.Generation_Result{.Refused, .Nonce})
	testing.expect_value(t, jobs.generation_view(&r.guard).startup, .Challenge)
	testing.expect_value(t, r.effects, before)
}

@(test)
generation_replay_pending_name_change_keeps_partial_start_frame :: proc(t: ^testing.T) {
	events := [?]Event{
		{.Init, 0, 0}, {.Install, 0, 0}, {.Approve, 1, 1}, {.Exec, 0, 0},
		{.Challenge, 0, 0}, {.Elect, 0, 0}, {.First_Sibling, 0, 0}, {.Before_Selection, 2, 0},
		{.Enqueue, 0, 0}, {.Before_Slot, 0, 0}, {.Before_Spawn, 0, 0}, {.Queue_Intent, 0, 0},
		{.Flush_Intent, 1, 0}, {.Queue_Prepared_Ack, 0, 0}, {.Flush_Prepared_Ack, 1, 0},
		{.Queue_Start_Ack, 0, 0},
	}
	r: Replay
	for event, i in events {
		expected: jobs.Generation_Decision = .Accepted
		if event.op == .Init {expected = .None}
		if event.op == .Approve {expected = .Approved}
		if !testing.expect_value(t, apply(&r, event, i).result.decision, expected) {return}
	}
	i := len(events)
	testing.expect_value(t, apply(&r, {.Flush_Start_Ack, 0, 0}, i).result.decision, .Partial)
	before := r.effects
	testing.expect(t, .Start_Bytes in before && .Start_Sent not_in before)
	testing.expect(t, apply(&r, {.Disturb, 26, 0}, i + 1).changed)
	testing.expect_value(t, apply(&r, {.Flush_Start_Ack, 1, 0}, i + 2).result,
		jobs.Generation_Result{.Indeterminate, .CLI_Inode})
	request, found := jobs.generation_request_view(&r.guard, r.request)
	view := jobs.generation_view(&r.guard)
	testing.expect(t, found && request.partial && !request.started && view.fenced)
	testing.expect_value(t, project_phase(view, request), 18)
	testing.expect_value(t, r.effects, before)
	pin: jobs.Generation_Pin
	testing.expect(t, jobs.generation_pin(&r.guard, view.session, &pin) && pin == pin_for(1))
}

@(test)
generation_replay_idle_status_cannot_represent_held_role_description :: proc(t: ^testing.T) {
	r: Replay
	apply(&r, {.Init, 0, 0}, 0)
	testing.expect_value(t, apply(&r, {.Install, 0, 0}, 1).result.decision, .Accepted)
	testing.expect(t, apply(&r, {.Disturb, 23, 0}, 2).changed)
	out := apply(&r, {.Reconcile, 1, 1}, 3)
	testing.expect(t, out.unsupported)
	testing.expect_value(t, out.result, jobs.Generation_Result{.Refused, .Recovery_Needed})
	testing.expect_value(t, r.drift, 23)

	full: Replay
	prefix := [?]Event{{.Init, 0, 0}, {.Install, 0, 0}, {.Disturb, 23, 0}}
	for event, row in prefix {
		apply_full(&full, event, row, sample_idle)
	}
	out = apply_full(&full, {.Reconcile, 1, 1}, len(prefix), sample_idle)
	testing.expect(t, !out.unsupported && !out.invalid)
	testing.expect_value(t, out.result, jobs.Generation_Result{.Reconciled, .App_Inode})
	testing.expect_value(t, full.drift, 0)
}
