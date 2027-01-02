#+test
package agentquota

import "core:testing"

failing_clock :: proc(ctx: rawptr) -> (u64, u64, bool) { return 0, 0, false }

@(test)
test_route_source_matrix :: proc(t: ^testing.T) {
	for route in Route.Claude..=Route.Kiro {
		for source in Source.OAuth..=Source.Text {
			want := (route == .Claude && source == .OAuth) ||
				(route == .Codex && (source == .Wham || source == .Session)) ||
				((route == .Gemini || route == .Antigravity) && source == .Status) ||
				(route == .Muse && source == .Allowance) || (route == .Kiro && source == .Text)
			testing.expect(t, supported(Key{route = route, source = source}) == want)
		}
	}
}

@(test)
test_admission_failures_preserve_selection :: proc(t: ^testing.T) {
	r: Reader
	testing.expect(t, init(&r, 42))
	key := Key{route = .Claude, source = .OAuth, transport = .Response, account = 8, generation = 9}
	req := Request{key = key, grant_id = 3, budget_ms = 1, max_age_ms = 86400000}
	grant := Grant{key = key, id = 3, expiry_ms = 11}
	now: u64 = 10
	clock := Clock{ctx = &now, sample = sample_test_clock}
	first, code := begin(&r, req, grant, clock)
	testing.expect(t, code == .Ok)
	bad := req
	bad.budget_ms = 0
	_, code = begin(&r, bad, grant, clock)
	testing.expect(t, code == .Invalid)
	bad = req
	bad.key.source = .Wham
	_, code = begin(&r, bad, grant, clock)
	testing.expect(t, code == .Unsupported)
	wrong := grant
	wrong.key.account += 1
	_, code = begin(&r, req, wrong, clock)
	testing.expect(t, code == .Denied)
	_, code = begin(&r, req, grant, Clock{sample = failing_clock})
	testing.expect(t, code == .Clock_Error)
	now = 11
	_, code = begin(&r, req, grant, clock)
	testing.expect(t, code == .Expired_Grant)
	testing.expect(t, read(&r, first).code == .In_Progress && r.serial == 1)
	wrong_ticket := first
	wrong_ticket.key.account += 1
	testing.expect(t, !cancel(&r, wrong_ticket))
	testing.expect(t, read(&r, wrong_ticket).code == .Superseded)
	testing.expect(t, cancel(&r, first) && !cancel(&r, first))
	testing.expect(t, read(&r, first).code == .Cancelled)
}

@(test)
test_exhaustion_and_aba :: proc(t: ^testing.T) {
	r: Reader
	testing.expect(t, init(&r, 1))
	key := Key{route = .Gemini, source = .Status, transport = .Response, account = 1, generation = 1}
	req := Request{key = key, grant_id = 1, budget_ms = 1}
	grant := Grant{key = key, id = 1, expiry_ms = 2}
	now: u64 = 1
	clock := Clock{ctx = &now, sample = sample_test_clock}
	a, _ := begin(&r, req, grant, clock)
	req.key.route = .Antigravity
	grant.key = req.key
	b, _ := begin(&r, req, grant, clock)
	req.key = key
	grant.key = key
	a2, code := begin(&r, req, grant, clock)
	testing.expect(t, code == .Ok && a2.serial == 3 && a2 != a && b != a)
	testing.expect(t, read(&r, a).code == .Superseded && !cancel(&r, a))
	r.serial = max(u64)
	_, code = begin(&r, req, grant, clock)
	testing.expect(t, code == .Exhausted && read(&r, a2).code == .In_Progress)
	testing.expect(t, revoke(&r) && !revoke(&r))
}
