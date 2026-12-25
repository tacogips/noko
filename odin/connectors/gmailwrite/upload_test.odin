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
