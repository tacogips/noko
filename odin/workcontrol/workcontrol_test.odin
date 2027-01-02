#+test
package workcontrol

import "core:testing"

@(private = "file")
ENTRY :: Digest{0 = 1, 1 = 2, 2 = 3}
@(private = "file")
SECOND :: u64(1_000_000_000)

@(private = "file")
fresh :: proc(t: ^testing.T, a: Action = .Accept) -> (g: Grant) {
	testing.expect(t, wc_init(&g, a, 7, 5, 3, ENTRY, 100, 10 * SECOND))
	return
}

@(private = "file")
good :: proc(a: Action = .Accept) -> Binding {
	return Binding{action = a, version = 5, revision = 3, entry = ENTRY, scope_ok = true, proof_ok = true}
}

@(test)
init_rejects_invalid_bindings_without_change :: proc(t: ^testing.T) {
	g: Grant
	testing.expect(t, !wc_init(&g, .None, 1, 1, 1, ENTRY, 0, SECOND))
	testing.expect(t, !wc_init(&g, Action(9), 1, 1, 1, ENTRY, 0, SECOND))
	testing.expect(t, !wc_init(&g, .Assign, 0, 1, 1, ENTRY, 0, SECOND))
	testing.expect(t, !wc_init(&g, .Assign, 1, 0, 1, ENTRY, 0, SECOND))
	testing.expect(t, !wc_init(&g, .Assign, 1, 1, 0, ENTRY, 0, SECOND))
	testing.expect(t, !wc_init(&g, .Assign, 1, MAX_COUNTER, 1, ENTRY, 0, SECOND), "no room for one increment")
	testing.expect(t, !wc_init(&g, .Assign, 1, 1, MAX_COUNTER, ENTRY, 0, SECOND), "no room for one increment")
	testing.expect(t, !wc_init(&g, .Assign, 1, 1, 1, Digest{}, 0, SECOND), "zero entry")
	testing.expect(t, !wc_init(&g, .Assign, 1, 1, 1, ENTRY, 0, SECOND - 1), "ttl below one second")
	testing.expect(t, !wc_init(&g, .Assign, 1, 1, 1, ENTRY, 0, 60 * SECOND + 1), "ttl above sixty seconds")
	testing.expect(t, !wc_init(&g, .Assign, 1, 1, 1, ENTRY, MAX_COUNTER - SECOND + 1, SECOND), "deadline overflow")
	testing.expect_value(t, g, Grant{})
	testing.expect(t, wc_init(&g, .Reopen, 1, MAX_COUNTER - 1, MAX_COUNTER - 1, ENTRY, 0, 60 * SECOND))
	testing.expect(t, wc_invariant(&g))
}

@(test)
happy_path_counts_stay_ordered :: proc(t: ^testing.T) {
	for a in Action.Assign ..= Action.Reopen {
		g := fresh(t, a)
		testing.expect(t, wc_reserve(&g, 7) && wc_invariant(&g))
		testing.expect(t, wc_dispatch(&g, 7, good(a), 101) && wc_invariant(&g))
		testing.expect(t, wc_apply(&g, 7, 102) && wc_invariant(&g))
		testing.expect(t, wc_settle(&g, 7, true) && wc_invariant(&g))
		testing.expect(t, wc_reply(&g, 7, 103) && wc_invariant(&g))
		testing.expect_value(t, g.replies, u8(1))
	}
}

@(test)
every_repeat_and_skip_is_refused_without_change :: proc(t: ^testing.T) {
	g := fresh(t)
	before := g
	testing.expect(t, !wc_dispatch(&g, 7, good(), 101), "dispatch needs an attempt")
	testing.expect(t, !wc_apply(&g, 7, 101), "apply needs a dispatch")
	testing.expect(t, !wc_settle(&g, 7, true), "settlement needs a dispatch")
	testing.expect(t, !wc_reply(&g, 7, 101), "reply needs a confirmation")
	testing.expect_value(t, g, before)
	testing.expect(t, wc_reserve(&g, 7))
	before = g
	testing.expect(t, !wc_reserve(&g, 7), "second attempt")
	testing.expect_value(t, g, before)
	testing.expect(t, wc_dispatch(&g, 7, good(), 101))
	before = g
	testing.expect(t, !wc_dispatch(&g, 7, good(), 101), "duplicate dispatch")
	testing.expect(t, !wc_settle(&g, 7, true), "confirmation needs the apply call")
	testing.expect_value(t, g, before)
	testing.expect(t, wc_apply(&g, 7, 101))
	before = g
	testing.expect(t, !wc_apply(&g, 7, 101), "duplicate apply")
	testing.expect_value(t, g, before)
}

@(test)
dispatch_needs_every_binding_and_the_proof :: proc(t: ^testing.T) {
	cases := []struct {
		name: string,
		mut:  proc(b: ^Binding),
	} {
		{"action", proc(b: ^Binding) { b.action = .Deliver }},
		{"version", proc(b: ^Binding) { b.version = 6 }},
		{"revision", proc(b: ^Binding) { b.revision = 4 }},
		{"entry", proc(b: ^Binding) { b.entry[0] = 9 }},
		{"scope", proc(b: ^Binding) { b.scope_ok = false }},
		{"proof", proc(b: ^Binding) { b.proof_ok = false }},
	}
	for c in cases {
		g := fresh(t)
		testing.expect(t, wc_reserve(&g, 7))
		before := g
		b := good()
		c.mut(&b)
		testing.expect(t, !wc_dispatch_ok(&g, 7, b, 101), c.name)
		testing.expect(t, !wc_dispatch(&g, 7, b, 101), c.name)
		testing.expect_value(t, g, before)
	}
	g := fresh(t)
	testing.expect(t, wc_reserve(&g, 7))
	testing.expect(t, !wc_dispatch(&g, 8, good(), 101), "foreign generation")
	testing.expect(t, !wc_dispatch(&g, 0, good(), 101), "zero generation")
	testing.expect(t, wc_dispatch(&g, 7, good(), 101))
}

@(test)
expiry_is_exclusive_at_equality_and_retires :: proc(t: ^testing.T) {
	g := fresh(t)
	deadline := g.deadline
	testing.expect_value(t, deadline, u64(100) + 10 * SECOND)
	testing.expect(t, wc_reserve(&g, 7))
	testing.expect(t, !wc_expired(&g, deadline - 1))
	testing.expect(t, wc_expired(&g, deadline))
	testing.expect(t, !wc_dispatch(&g, 7, good(), deadline), "expired at equality")
	testing.expect(t, g.retired && g.dispatches == 0)
	testing.expect(t, !wc_dispatch(&g, 7, good(), 101), "retirement is permanent")
	h := fresh(t)
	testing.expect(t, wc_reserve(&h, 7) && wc_dispatch(&h, 7, good(), deadline - 1))
	testing.expect(t, !wc_apply(&h, 7, deadline), "expiry before handoff")
	testing.expect(t, h.applies == 0 && h.retired)
	testing.expect(t, wc_settle(&h, 7, false), "cleanup finishes after retirement")
	testing.expect(t, wc_invariant(&h))
}

@(test)
late_success_is_suppressed_and_never_rearmed :: proc(t: ^testing.T) {
	g := fresh(t)
	testing.expect(t, wc_reserve(&g, 7) && wc_dispatch(&g, 7, good(), 101) && wc_apply(&g, 7, 102))
	deadline := g.deadline
	testing.expect(t, wc_settle(&g, 7, true), "publication already happened")
	testing.expect(t, !wc_reply(&g, 7, deadline), "late success")
	testing.expect_value(t, g.replies, u8(0))
	testing.expect(t, !wc_reserve(&g, 7))
	testing.expect(t, !wc_can_rearm(&g))
	h := fresh(t)
	testing.expect(t, wc_reserve(&h, 7) && wc_dispatch(&h, 7, good(), 101) && wc_apply(&h, 7, 102))
	testing.expect(t, wc_settle(&h, 7, true) && wc_reply(&h, 7, 103) && wc_retire(&h))
	testing.expect(t, !wc_reserve(&h, 7) && !wc_dispatch(&h, 7, good(), 104) && !wc_reply(&h, 7, 104))
	testing.expect(t, !wc_retire(&h), "retirement is monotone")
	testing.expect(t, wc_invariant(&h))
}

@(test)
a_refused_edit_closes_without_a_confirmation :: proc(t: ^testing.T) {
	g := fresh(t)
	testing.expect(t, wc_reserve(&g, 7) && wc_dispatch(&g, 7, good(), 101) && wc_apply(&g, 7, 102))
	testing.expect(t, wc_settle(&g, 7, false))
	testing.expect(t, !wc_settle(&g, 7, true) && !wc_settle(&g, 7, false), "settle once")
	testing.expect(t, !wc_reply(&g, 7, 103))
	testing.expect_value(t, g.confirmed, u8(0))
	testing.expect(t, wc_invariant(&g))
}

@(test)
slot_fill_keeps_the_reserved_width :: proc(t: ^testing.T) {
	slot: [MAX_DECIMAL_DIGITS + 2]u8
	testing.expect(t, wc_fill_decimal(slot[:], 0))
	testing.expect(t, slot[0] == '"' && slot[1] == '0' && slot[2] == '"')
	for k in 3 ..< len(slot) { testing.expect_value(t, slot[k], u8(' ')) }
	testing.expect(t, wc_fill_decimal(slot[:], MAX_COUNTER))
	testing.expect_value(t, string(slot[:]), `"18446744073709551615"`)
	testing.expect(t, !wc_fill_decimal(slot[:5], 1))
	word: [10]u8
	testing.expect(t, wc_fill_text(word[:], 8, "active"))
	testing.expect(t, string(word[:8]) == `"active"` && word[8] == ' ' && word[9] == ' ')
	testing.expect(t, !wc_fill_text(word[:], 8, "bad\"x"))
	testing.expect(t, !wc_fill_text(word[:], 8, "waytoolongg"))
	testing.expect(t, !wc_fill_text(word[:], 8, ""))
}

@(test)
action_names_match_the_cli :: proc(t: ^testing.T) {
	names := [?]string{"assign", "deliver", "reject", "retry", "supersede", "accept", "reopen"}
	for n, i in names { testing.expect_value(t, wc_action_of(n), Action(i + 1)) }
	for n in ([]string{"", "register", "request", "takeover", "ASSIGN", "assign "}) { testing.expect_value(t, wc_action_of(n), Action.None) }
}
