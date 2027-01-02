#+test
package agentquota

import "core:testing"

sample_test_clock :: proc(ctx: rawptr) -> (u64, u64, bool) {
	return (^u64)(ctx)^, 1000, true
}

@(test)
test_selection_admission :: proc(t: ^testing.T) {
	r: Reader
	testing.expect(t, init(&r, 7))
	key := Key{route = .Gemini, account = 2, generation = 3, source = .Status, transport = .Response}
	req := Request{key = key, grant_id = 4, budget_ms = 100}
	grant := Grant{key = key, id = 4, expiry_ms = 20}
	now: u64 = 10
	clock := Clock{ctx = &now, sample = sample_test_clock}
	first, code := begin(&r, req, grant, clock)
	testing.expect(t, code == .Ok && first.serial == 1)
	now = 20
	_, code = begin(&r, req, grant, clock)
	testing.expect(t, code == .Expired_Grant && read(&r, first).code == .In_Progress)
	testing.expect(t, cancel(&r, first))
	testing.expect(t, read(&r, first).code == .Cancelled)
	now = 10
	second: Ticket
	second, code = begin(&r, req, grant, clock)
	testing.expect(t, code == .Ok && second.serial == 2)
	testing.expect(t, read(&r, first).code == .Superseded)
	testing.expect(t, !cancel(&r, first))
	testing.expect(t, revoke(&r))
	testing.expect(t, read(&r, second).code == .Superseded)
}
