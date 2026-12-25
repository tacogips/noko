#+test
package configgraph

import "core:testing"

@(test)
only_the_granted_root_is_allowed :: proc(t: ^testing.T) {
	for grant in Grant {
		g: Gate
		testing.expect_value(t, gate_init(&g, grant, 7), grant != .None)
		for kind in Kind {
			for root in Root {
				want := (grant == .Read && kind == .Query && root == .Configuration) ||
				        (grant == .Update_Appearance && kind == .Mutation && root == .Update_Appearance)
				testing.expect_value(t, gate_allows(&g, 7, kind, root), want)
				testing.expect(t, !gate_allows(&g, 8, kind, root), "a foreign generation is denied")
			}
		}
	}
}

@(test)
one_attempt_one_dispatch_one_reply :: proc(t: ^testing.T) {
	g: Gate
	testing.expect(t, !gate_init(&g, .Read, 0))
	testing.expect(t, gate_init(&g, .Update_Appearance, 1))
	testing.expect(t, !gate_dispatch(&g, 1, .Mutation, .Update_Appearance), "no dispatch before the attempt")
	testing.expect(t, !gate_settle(&g, 1, true))
	testing.expect(t, !gate_reply(&g, 1))
	testing.expect(t, gate_reserve(&g, 1))
	testing.expect(t, !gate_reserve(&g, 1))
	testing.expect(t, !gate_dispatch(&g, 1, .Query, .Configuration))
	testing.expect(t, gate_dispatch(&g, 1, .Mutation, .Update_Appearance))
	testing.expect(t, !gate_dispatch(&g, 1, .Mutation, .Update_Appearance))
	testing.expect(t, !gate_reply(&g, 1), "no reply before confirmation")
	testing.expect(t, gate_settle(&g, 1, true))
	testing.expect(t, !gate_settle(&g, 1, false))
	testing.expect(t, gate_reply(&g, 1))
	testing.expect(t, !gate_reply(&g, 1))
}

@(test)
unconfirmed_and_retired_never_reply :: proc(t: ^testing.T) {
	g: Gate
	testing.expect(t, gate_init(&g, .Read, 2))
	testing.expect(t, gate_reserve(&g, 2) && gate_dispatch(&g, 2, .Query, .Configuration))
	testing.expect(t, gate_settle(&g, 2, false))
	testing.expect(t, !gate_reply(&g, 2))

	testing.expect(t, gate_init(&g, .Read, 3))
	testing.expect(t, gate_reserve(&g, 3) && gate_dispatch(&g, 3, .Query, .Configuration))
	testing.expect(t, gate_settle(&g, 3, true))
	gate_retire(&g)
	testing.expect(t, !gate_reply(&g, 3))
	testing.expect(t, !gate_allows(&g, 3, .Query, .Configuration))
}
