#+test
package workgraph

import "core:testing"

@(test)
prefix_takes_at_most_six_rows :: proc(t: ^testing.T) {
	cases := [?]struct {
		total, shown: int,
		truncated:    bool,
	}{{0, 0, false}, {1, 1, false}, {5, 5, false}, {6, 6, false}, {7, 6, true}, {1 << 40, 6, true}, {max(int), 6, true}}
	for c in cases {
		p := prefix(c.total)
		testing.expect_value(t, p.shown, c.shown)
		testing.expect_value(t, p.total, c.total)
		testing.expect_value(t, p.truncated, c.truncated)
	}
	testing.expect_value(t, prefix(-1), Prefix{})
}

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
