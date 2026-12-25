#+test
package eventquery

import "core:testing"

@(test)
bounds_cover_the_documented_edges :: proc(t: ^testing.T) {
	good := [?][2]i64{{0, 1}, {0, 32}, {4096, 64}, {1, 64}, {5, 2}}
	for g in good {
		a, l, ok := bounds_ok(g[0], g[1])
		testing.expect(t, ok && i64(a) == g[0] && i64(l) == g[1])
	}
	bad := [?][2]i64{{-1, 1}, {4097, 1}, {0, 0}, {0, 65}, {0, -1}, {min(i64), 1}, {0, max(i64)}, {max(i64), 1}}
	for b in bad {
		_, _, ok := bounds_ok(b[0], b[1])
		testing.expectf(t, !ok, "%v admitted", b)
	}
}

@(test)
admission_needs_every_part :: proc(t: ^testing.T) {
	full := Query_Ctx{true, true, true}
	testing.expect(t, admit(full, 0, 32))
	testing.expect(t, !admit({false, true, true}, 0, 32))
	testing.expect(t, !admit({true, false, true}, 0, 32))
	testing.expect(t, !admit({true, true, false}, 0, 32))
	testing.expect(t, !admit(full, 0, 0))
	testing.expect(t, !admit(full, 4097, 1))
}

@(test)
reads_and_publication_are_single_and_confirmed :: proc(t: ^testing.T) {
	testing.expect(t, may_read(true, 0))
	testing.expect(t, !may_read(true, 1))
	testing.expect(t, !may_read(false, 0))
	testing.expect(t, may_publish(true, true, true, 1))
	testing.expect(t, !may_publish(true, false, true, 1))
	testing.expect(t, !may_publish(true, true, false, 1))
	testing.expect(t, !may_publish(false, true, true, 1))
	testing.expect(t, !may_publish(true, true, true, 0))
	testing.expect(t, !may_publish(true, true, true, 2))
}
