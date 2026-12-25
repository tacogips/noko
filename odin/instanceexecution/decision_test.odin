#+test
package instanceexecution

import "core:testing"

@(private = "file")
ONE :: Digests{revision = 1, instance = 1}
@(private = "file")
TWO :: Digests{revision = 2, instance = 2}

@(private = "file")
idle :: proc() -> Context {
	return {authorized = true, live = true, row = 1, birth = ONE, selection = {true, 1, ONE}, next = 4}
}

@(test)
execution_first_selection_must_match_birth :: proc(t: ^testing.T) {
	c := idle()
	c.selection = {}
	testing.expect_value(t, decide(c, {op = .Reload, expected = 1, candidate = TWO, applied = TWO}).reason, Reason.Mismatch)
	testing.expect_value(t, decide(c, {op = .Reload, expected = 1, candidate = ONE, applied = ONE}).effect, Effect.Select)
	c = idle()
	testing.expect_value(t, decide(c, {op = .Reload, expected = 1, candidate = TWO, applied = TWO}).effect, Effect.Select)
	same := decide(c, {op = .Reload, expected = 1, candidate = ONE, applied = ONE})
	testing.expect(t, same.reason == .None && same.effect == .None)
}

@(test)
execution_one_reservation_per_key :: proc(t: ^testing.T) {
	c := idle()
	first := decide(c, {op = .Run, expected = 1})
	testing.expect(t, first.effect == .Reserve && first.record.session == 4 && first.record.phase == .Starting)
	for phase in ([]Phase{.Starting, .Running, .Cancelling}) {
		c.held = first.record
		c.held.phase = phase
		testing.expect_value(t, decide(c, {op = .Run, expected = 1}).reason, Reason.Busy)
		testing.expect_value(t, decide(c, {op = .Reload, expected = 1, candidate = TWO, applied = TWO}).reason, Reason.Busy)
	}
}

@(test)
execution_denials_have_no_effect :: proc(t: ^testing.T) {
	c := idle()
	run := Request{op = .Run, expected = 1}
	denied := c
	denied.authorized = false
	removed := c
	removed.live = false
	updated := c
	updated.row = 2
	exhausted := c
	exhausted.next = MAX_SESSION
	spent := c
	spent.next = 0
	cases := [?]struct {c: Context, r: Request, why: Reason}{
		{denied, run, .Denied},
		{removed, run, .Not_Found},
		{c, {op = .Run, expected = 0}, .Stale},
		{updated, {op = .Run, expected = 2}, .Unselected},
		{exhausted, run, .Exhausted},
		{spent, run, .Exhausted},
	}
	for item in cases {
		got := decide(item.c, item.r)
		testing.expect_value(t, got.reason, item.why)
		testing.expect_value(t, got.effect, Effect.None)
	}
}

@(test)
execution_cancel_is_bound_to_its_session :: proc(t: ^testing.T) {
	c := idle()
	c.target = {session = 3, revision = 1, selected = ONE, phase = .Running}
	cancel := Request{op = .Cancel, expected = 1, session = 3, journaled = true}
	accepted := decide(c, cancel)
	testing.expect(t, accepted.effect == .Update && accepted.first && accepted.record.phase == .Cancelling)
	c.target = accepted.record
	repeat := decide(c, cancel)
	testing.expect(t, repeat.effect == .Signal && !repeat.first)
	foreign_session := cancel
	foreign_session.session = 2
	testing.expect_value(t, decide(c, foreign_session).reason, Reason.Not_Found)
	stale := cancel
	stale.expected = 2
	testing.expect_value(t, decide(c, stale).reason, Reason.Stale)
	early := cancel
	early.journaled = false
	testing.expect_value(t, decide(c, early).reason, Reason.Unavailable)
}

@(test)
execution_completion_wins_and_settled_is_final :: proc(t: ^testing.T) {
	c := idle()
	c.target = {session = 3, revision = 1, selected = ONE, phase = .Cancelling}
	done := decide(c, {op = .Settle, session = 3, outcome = .Completed})
	testing.expect(t, done.effect == .Update && done.record.phase == .Completed)
	c.target = done.record
	testing.expect_value(t, decide(c, {op = .Settle, session = 3, outcome = .Cancelled}).reason, Reason.Settled)
	testing.expect_value(t, decide(c, {op = .Settle, session = 3, outcome = .Completed}).effect, Effect.None)
	testing.expect_value(t, decide(c, {op = .Cancel, expected = 1, session = 3, journaled = true}).reason, Reason.Settled)
	testing.expect_value(t, decide(c, {op = .Abandon, session = 3}).reason, Reason.Settled)
}

@(test)
execution_start_and_abandon_recheck :: proc(t: ^testing.T) {
	c := idle()
	c.target = {session = 3, revision = 1, selected = ONE, phase = .Starting}
	start := Request{op = .Start, session = 3}
	testing.expect_value(t, decide(c, start).record.phase, Phase.Running)
	edited := c
	edited.row = 2
	testing.expect_value(t, decide(edited, start).reason, Reason.Stale)
	testing.expect_value(t, decide(c, {op = .Abandon, session = 3}).effect, Effect.Release)
	testing.expect_value(t, decide(c, {op = .Abandon, session = 3, journaled = true}).reason, Reason.Busy)
}

@(test)
execution_selection_stores_the_applied_digests :: proc(t: ^testing.T) {
	c := idle()
	c.selection = {}
	// The authored file must match birth. What is stored is the applied one.
	chosen := decide(c, {op = .Reload, expected = 1, candidate = ONE, applied = TWO})
	testing.expect_value(t, chosen.effect, Effect.Select)
	testing.expect(t, chosen.selection.digests == TWO)
	other := decide(c, {op = .Reload, expected = 1, candidate = TWO, applied = ONE})
	testing.expect_value(t, other.reason, Reason.Mismatch)
	testing.expect_value(t, other.effect, Effect.None)
}
