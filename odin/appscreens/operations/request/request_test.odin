#+test
package operations_request

import "core:testing"
import x "../../../instanceexecution"

@(test)
fresh_confirmation_is_the_only_admission :: proc(t: ^testing.T) {
	r := x.Record{session = 7, revision = 4}
	d := x.Decision{effect = .Reserve, record = r}
	testing.expect_value(t, classify(.Preview, false, r, {}, false, d), Decision.Preview)
	testing.expect_value(t, classify(.Preview, true, r, {}, false, d), Decision.Preview)
	testing.expect_value(t, classify(.Confirm, false, r, {}, false, d), Decision.Stale)
	testing.expect_value(t, classify(.Confirm, true, r, {}, false, d), Decision.Admit)
	testing.expect_value(t, classify(.Lookup, true, r, {}, false, d), Decision.Stale)
}

@(test)
identical_record_is_lookup_through_every_phase :: proc(t: ^testing.T) {
	r := x.Record{session = 7, revision = 4, selected = {{0 = 1}, {0 = 2}}}
	for phase in x.Phase {
		stored := r
		stored.phase = phase
		testing.expect_value(t, classify(.Confirm, true, r, stored, false, {}), Decision.Lookup)
		testing.expect_value(t, classify(.Lookup, false, r, stored, false, {}), Decision.Lookup)
		testing.expect_value(t, classify(.Confirm, true, r, stored, true, {}), Decision.Stale)
	}
}

@(test)
changed_or_consumed_proposal_is_stale :: proc(t: ^testing.T) {
	r := x.Record{session = 7, revision = 4, selected = {{0 = 1}, {0 = 2}}}
	for other in ([?]x.Record{
		{session = 8, revision = 4, selected = {{0 = 1}, {0 = 2}}},
		{session = 7, revision = 5, selected = {{0 = 1}, {0 = 2}}},
		{session = 7, revision = 4, selected = {{0 = 2}, {0 = 2}}},
		{session = 7, revision = 4, selected = {{0 = 1}, {0 = 3}}},
	}) {
		testing.expect_value(t, classify(.Confirm, true, r, other, false, {}), Decision.Stale)
		testing.expect_value(t, classify(.Confirm, true, r, {}, false, {effect = .Reserve, record = other}), Decision.Stale)
	}
}

@(test)
exhaustion_and_denial_do_not_issue_a_preview :: proc(t: ^testing.T) {
	for n in ([?]u64{0, x.MAX_SESSION, max(u64)}) {
		r := x.Record{session = n, revision = 4}
		testing.expect_value(t, classify(.Preview, false, r, {}, false, {effect = .Reserve, record = r}), Decision.Stale)
	}
	r := x.Record{session = 7, revision = 4}
	testing.expect_value(t, classify(.Confirm, true, r, {}, false, {reason = .Busy, effect = .Reserve, record = r}), Decision.Stale)
}

@(test)
cursor_is_bound_to_exact_terminal_chain :: proc(t: ^testing.T) {
	cursor := Cursor{session = 7, head = 67, after = 33, chain = {0 = 1}}
	for after in ([?]u64{0, 33, 67}) {
		same := cursor
		same.after = after
		testing.expect(t, page_matches(same, cursor))
	}
	for other in ([?]Cursor{
		{}, {session = 8, head = 67, after = 33, chain = {0 = 1}},
		{session = 7, head = 68, after = 33, chain = {0 = 1}},
		{session = 7, head = 67, after = 33, chain = {0 = 2}},
		{session = 7, head = 67, after = 68, chain = {0 = 1}},
	}) {
		testing.expect(t, !page_matches(other, cursor))
	}
}
