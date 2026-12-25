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
