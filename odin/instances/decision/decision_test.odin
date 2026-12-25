#+test
package instancedecision

import "core:testing"

R :: Record(int, int)
Q :: Request(int, int)

@(test)
create_rename_delete_recreate_advances_once :: proc(t: ^testing.T) {
	a, reason, effect := step(R{}, Q{verb = .Create, binding = 7, name = 1}, 0)
	testing.expect(t, reason == .None && effect == .Install && a == R{.Live, 1, 7, 1})
	b, r2, e2 := step(a, Q{verb = .Update, expected = 1, binding = 9, name = 1}, 1)
	testing.expect(t, r2 == .None && e2 == .Rename && b == R{.Live, 2, 7, 1})
	c, r3, e3 := step(b, Q{verb = .Remove, expected = 2}, 1)
	testing.expect(t, r3 == .None && e3 == .Tombstone && c == R{.Deleted, 3, 0, 0})
	d, r4, e4 := step(c, Q{verb = .Create, expected = 3, binding = 8, name = 2}, 1)
	testing.expect(t, r4 == .None && e4 == .Install && d == R{.Live, 4, 8, 2})
	for old in u64(0) ..< 4 {
		for verb in ([]Verb{.Update, .Remove}) {
			n, why, fx := step(d, Q{verb = verb, expected = old, name = 5}, 1)
			testing.expect(t, why == .Stale && fx == .None && n == d)
		}
	}
}

@(test)
refusals_leave_the_record_unchanged :: proc(t: ^testing.T) {
	live := R{.Live, 3, 7, 1}
	gone := R{.Deleted, 4, 0, 0}
	n, why, _ := step(live, Q{verb = .Create, expected = 3}, 1)
	testing.expect(t, why == .Already_Exists && n == live)
	for verb in ([]Verb{.Show, .Update, .Remove}) {
		for prior in ([]R{{}, gone}) {
			m, reason, fx := step(prior, Q{verb = verb, expected = prior.revision}, 1)
			testing.expect(t, reason == .Not_Found && fx == .None && m == prior)
		}
	}
	m, reason, _ := step(gone, Q{verb = .Create, expected = 0}, 1)
	testing.expect(t, reason == .Stale && m == gone)
}

@(test)
capacity_and_revision_bounds :: proc(t: ^testing.T) {
	_, ok_reason, _ := step(R{}, Q{verb = .Create}, MAX_KEYS - 1)
	testing.expect_value(t, ok_reason, Reason.None)
	_, full, _ := step(R{}, Q{verb = .Create}, MAX_KEYS)
	testing.expect_value(t, full, Reason.Limit)
	// A deleted key is already counted, so a full store can reuse it.
	_, reuse, _ := step(R{.Deleted, 2, 0, 0}, Q{verb = .Create, expected = 2}, MAX_KEYS)
	testing.expect_value(t, reuse, Reason.None)
	top := R{.Live, MAX_REVISION, 1, 1}
	n, why, _ := step(top, Q{verb = .Update, expected = MAX_REVISION}, 1)
	testing.expect(t, why == .Limit && n == top)
}

@(test)
implicit_expectation_selects_the_prior_revision :: proc(t: ^testing.T) {
	priors := []R{{}, {.Live, 4, 1, 1}, {.Deleted, 4, 0, 0}}
	for prior in priors {
		for verb in Verb {
			explicit := Q{verb = verb, expected = prior.revision, binding = 2, name = 2}
			implicit := explicit
			implicit.expectation, implicit.expected = .Implicit, 99
			a, a_why, a_fx := step(prior, explicit, 1)
			b, b_why, b_fx := step(prior, implicit, 1)
			testing.expect(t, a == b && a_why == b_why && a_fx == b_fx)
		}
	}
	top := R{.Live, MAX_REVISION, 1, 1}
	_, why, _ := step(top, Q{verb = .Update, expectation = .Implicit}, 1)
	testing.expect_value(t, why, Reason.Limit)
	live := R{.Live, 2, 1, 1}
	kept, _, _ := step(live, Q{verb = .Update, expectation = .Implicit, binding = 7}, 1)
	moved, _, _ := step(live, Q{verb = .Update, expectation = .Implicit, binding = 7, rebind = true}, 1)
	testing.expect(t, kept.binding == 1 && moved.binding == 7 && moved.revision == 3)
	grant := Grant{launch = .User, workflow_scope = .Project}
	_, allowed := partition(grant, true, .Project)
	_, omitted := expectation(grant, false)
	testing.expect(t, !allowed && !omitted && !selector_granted(grant, .Auto))
	grant.catalog, grant.extra = true, true
	scope, ok := partition(grant, true, .Project)
	testing.expect(t, ok && scope == .Project && selector_granted(grant, .Auto) && !selector_granted(grant, .User))
}

@(test)
key_equality_uses_every_part :: proc(t: ^testing.T) {
	a := Key{"p", .User, "i"}
	testing.expect(t, same_key(a, Key{"p", .User, "i"}))
	testing.expect(t, !same_key(a, Key{"q", .User, "i"}))
	testing.expect(t, !same_key(a, Key{"p", .Project, "i"}))
	testing.expect(t, !same_key(a, Key{"p", .User, "I"}))
}
