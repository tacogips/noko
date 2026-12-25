#+test
package diffgraph

import "core:testing"

@(test)
grant_needs_every_condition :: proc(t: ^testing.T) {
	testing.expect(t, grant(true, true, true, true, true, 0))
	testing.expect(t, !grant(false, true, true, true, true, 0))
	testing.expect(t, !grant(true, false, true, true, true, 0))
	testing.expect(t, !grant(true, true, false, true, true, 0))
	testing.expect(t, !grant(true, true, true, false, true, 0))
	testing.expect(t, !grant(true, true, true, true, false, 0))
	testing.expect(t, !grant(true, true, true, true, true, 1))
}

@(test)
admit_is_exact :: proc(t: ^testing.T) {
	for p in ([2]bool{false, true}) {
		for q in ([2]bool{false, true}) {
			for r in ([2]bool{false, true}) {
				testing.expect_value(t, admit(p, q, r), p && q && r)
			}
		}
	}
}

@(test)
scope_needs_a_root_and_nonzero_ids :: proc(t: ^testing.T) {
	testing.expect(t, scope_valid(1, 2, true))
	testing.expect(t, scope_valid(7, 7, true))
	testing.expect(t, scope_valid(max(u64), 1, true))
	testing.expect(t, !scope_valid(0, 2, true))
	testing.expect(t, !scope_valid(1, 0, true))
	testing.expect(t, !scope_valid(1, 2, false))
}

@(test)
confirmation_binds_the_ordered_pair :: proc(t: ^testing.T) {
	testing.expect(t, confirmed(true, 1, 2, 1, 2, 5, 6))
	testing.expect(t, confirmed(true, 3, 3, 3, 3, 1, 1))
	// A reversed pair, a foreign side and a failed owner never confirm.
	testing.expect(t, !confirmed(true, 1, 2, 2, 1, 5, 6))
	testing.expect(t, !confirmed(true, 1, 2, 1, 3, 5, 6))
	testing.expect(t, !confirmed(true, 1, 2, 3, 2, 5, 6))
	testing.expect(t, !confirmed(false, 1, 2, 1, 2, 5, 6))
	testing.expect(t, !confirmed(true, 1, 2, 1, 2, 0, 6))
	testing.expect(t, !confirmed(true, 1, 2, 1, 2, 5, 0))
	testing.expect(t, !confirmed(true, 0, 0, 0, 0, 5, 6))
	testing.expect(t, !ids_match(1, 2, 2, 1))
	testing.expect(t, ids_match(4, 4, 4, 4))
}

@(test)
settlement_and_publication_need_everything :: proc(t: ^testing.T) {
	testing.expect(t, settles(true, true))
	testing.expect(t, !settles(true, false))
	testing.expect(t, !settles(false, true))
	testing.expect(t, publish(true, true, true, 1, false))
	testing.expect(t, !publish(false, true, true, 1, false))
	testing.expect(t, !publish(true, false, true, 1, false))
	testing.expect(t, !publish(true, true, false, 1, false))
	testing.expect(t, !publish(true, true, true, 0, false))
	testing.expect(t, !publish(true, true, true, 2, false))
	testing.expect(t, !publish(true, true, true, 1, true))
}

@(test)
budgets_hold_exactly_at_the_maximum :: proc(t: ^testing.T) {
	nodes, ok := nodes_for(MAX_ENTRIES)
	testing.expect(t, ok)
	testing.expect_value(t, nodes, 7701)
	testing.expect(t, nodes <= NODE_CAP)
	bytes, bytes_ok := response_bound(MAX_ENTRIES)
	testing.expect(t, bytes_ok && bytes <= RESPONSE_CAP)
	testing.expect(t, budget_ok(0))
	testing.expect(t, budget_ok(1))
	testing.expect(t, budget_ok(MAX_ENTRIES))
	testing.expect(t, !budget_ok(MAX_ENTRIES + 1))
	testing.expect(t, !budget_ok(-1))
	testing.expect(t, !budget_ok(max(int)))
	testing.expect(t, !budget_ok(min(int)))
	_, big := nodes_for(max(int))
	testing.expect(t, !big)
	_, big_bytes := response_bound(max(int))
	testing.expect(t, !big_bytes)
}

@(test)
int_bounds_are_the_graphql_int_range :: proc(t: ^testing.T) {
	testing.expect(t, int_ok(0))
	testing.expect(t, int_ok(2147483647))
	testing.expect(t, !int_ok(2147483648))
	testing.expect(t, !int_ok(4294967295))
	testing.expect(t, !int_ok(max(u64)))
}
