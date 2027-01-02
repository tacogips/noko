#+test
package connector_gmailwrite

import "core:testing"

@(test)
one_loss_then_done :: proc(t: ^testing.T) {
	u := Upload{total = 10, requests = 1}
	step: Upload_Step
	u, step = upload_next(u, {kind = .Lost})
	testing.expect_value(t, step, Upload_Step.Ask)
	testing.expect_value(t, u, Upload{total = 10, requests = 2, asking = true, unsure = true})
	u, step = upload_next(u, {kind = .Incomplete, have = 2})
	testing.expect_value(t, step, Upload_Step.Send)
	testing.expect_value(t, u, Upload{total = 10, offset = 2, requests = 3, unsure = true})
	u, step = upload_next(u, {kind = .Done})
	testing.expect_value(t, step, Upload_Step.Accepted)
	// A refusal after a lost answer does not show that nothing was sent, and an
	// answer outside the message is not believed.
	_, step = upload_next(u, {kind = .Refused})
	testing.expect_value(t, step, Upload_Step.Unknown)
	_, step = upload_next(u, {kind = .Incomplete, have = 1})
	testing.expect_value(t, step, Upload_Step.Unknown)
	_, step = upload_next(u, {kind = .Incomplete, have = 10})
	testing.expect_value(t, step, Upload_Step.Unknown)
}

@(test)
requests_end :: proc(t: ^testing.T) {
	lost := Upload{total = 10, requests = 1}
	step: Upload_Step
	for _ in 0 ..< 15 {
		lost, step = upload_next(lost, {kind = .Lost})
		testing.expect_value(t, step, Upload_Step.Ask)
	}
	testing.expect_value(t, lost.requests, 16)
	_, step = upload_next(lost, {kind = .Lost})
	testing.expect_value(t, step, Upload_Step.Unknown)

	unsent := Upload{total = 10, requests = 1}
	for _ in 0 ..< 15 {
		unsent, step = upload_next(unsent, {kind = .Unsent})
		testing.expect_value(t, step, Upload_Step.Send)
	}
	testing.expect_value(t, unsent.requests, 16)
	_, step = upload_next(unsent, {kind = .Unsent})
	testing.expect_value(t, step, Upload_Step.Refused)
}

// A cancel that arrives with a contradictory answer must not turn "unknown"
// into "cancelled, nothing sent".
@(test)
a_cancel_keeps_an_unknown_verdict :: proc(t: ^testing.T) {
	ends := [?]struct {
		from: Upload,
		have: int,
	} {
		// Every byte is acknowledged, yet there is no accepted answer.
		{Upload{total = 10, requests = 1}, 10},
		// The acknowledgement went backwards.
		{Upload{total = 10, offset = 5, requests = 2}, 2},
	}
	for e in ends {
		u, step := upload_next(e.from, {kind = .Incomplete, have = e.have})
		testing.expect_value(t, step, Upload_Step.Unknown)
		testing.expect(t, !u.unsure)
		cancels, _ := upload_cancel(u, step, false)
		testing.expect(t, !cancels)
	}
	// An accepted upload is reported as such.
	u, step := upload_next(Upload{total = 10, requests = 1}, {kind = .Done})
	cancels, _ := upload_cancel(u, step, false)
	testing.expect(t, !cancels)
	// An upload that would go on is cancelled, with what is known by then.
	u, step = upload_next(Upload{total = 10, requests = 1}, {kind = .Incomplete, have = 2})
	testing.expect_value(t, step, Upload_Step.Send)
	unknown: bool
	cancels, unknown = upload_cancel(u, step, false)
	testing.expect(t, cancels && !unknown)
	u, step = upload_next(Upload{total = 10, requests = 1}, {kind = .Lost})
	cancels, unknown = upload_cancel(u, step, false)
	testing.expect(t, cancels && unknown)
}

@(test)
stalls_end_and_progress_resets_them :: proc(t: ^testing.T) {
	u := Upload{total = 10, requests = 1}
	step: Upload_Step
	for have, i in ([]int{0, 0, 3, 3, 3}) {
		u, step = upload_next(u, {kind = .Incomplete, have = have})
		testing.expectf(t, step == .Send, "answer %d: %v", i, step)
	}
	testing.expect_value(t, u.stalls, 2)
	// The third answer in a row without a new byte ends it, for certain here and
	// in doubt after a loss.
	_, step = upload_next(u, {kind = .Incomplete, have = 3})
	testing.expect_value(t, step, Upload_Step.Refused)
	u.unsure = true
	_, step = upload_next(u, {kind = .Incomplete, have = 3})
	testing.expect_value(t, step, Upload_Step.Unknown)
	u, step = upload_next(u, {kind = .Incomplete, have = 4})
	testing.expect_value(t, step, Upload_Step.Send)
	testing.expect_value(t, u.stalls, 0)
}

@(test)
the_budget_counts_requests_and_bytes :: proc(t: ^testing.T) {
	// The opening request carries none of the message, then three whole copies.
	b := Upload_Budget{total = 5}
	fits: bool
	for mime in ([]int{0, 5, 5, 5}) {
		b, fits = budget_admit(b, mime)
		testing.expect(t, fits)
	}
	testing.expect_value(t, b, Upload_Budget{requests = 4, bytes = 15, total = 5})
	_, fits = budget_admit(b, 1)
	testing.expect(t, !fits)
	for b.requests < 16 {
		b, fits = budget_admit(b, 0)
		testing.expect(t, fits)
	}
	kept: Upload_Budget
	kept, fits = budget_admit(b, 0)
	testing.expect(t, !fits)
	testing.expect_value(t, kept, b)
	// A length whose copies do not fit an int admits nothing.
	_, fits = budget_admit({total = max(int) / 3 + 1}, 0)
	testing.expect(t, !fits)
	_, fits = budget_admit({total = max(int) / 3, bytes = max(int) - 1}, 1)
	testing.expect(t, !fits)
	_, fits = budget_admit({total = 5}, -1)
	testing.expect(t, !fits)
}
