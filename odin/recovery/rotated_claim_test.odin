#+test
package recovery

import "core:testing"

// Restart regression (tests/progress_cuts). Host recovery rotates an unclaimed
// reservation to a higher attempt of the same ticket. The first claim accepts
// that key and refuses an older attempt or another ticket.
@(test)
first_claim_accepts_only_a_rotated_reservation_of_its_ticket :: proc(t: ^testing.T) {
	e := new(Engine)
	defer free(e)
	e.first.ticket.serial = 2
	e.first.attempt = 2

	req := Request{op = .Claim, key = e.first}
	req.key.attempt = 3
	_, why := resolve_first_claim(e, req)
	testing.expect_value(t, why, Reason.None)

	req.key.attempt = 1
	_, why = resolve_first_claim(e, req)
	testing.expect_value(t, why, Reason.Not_Fresh)

	req.key.attempt = 3
	req.key.ticket.serial = 3
	_, why = resolve_first_claim(e, req)
	testing.expect_value(t, why, Reason.Not_Fresh)

	req.key = e.first
	req.key.identity.run_id += 1
	_, why = resolve_first_claim(e, req)
	testing.expect_value(t, why, Reason.Not_Fresh)
}
