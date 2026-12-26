#+test
#+build darwin
package runhost

import rs "../runstate"
import st "../runstore"
import "core:testing"

@(test)
task_observe_skips_the_header_revision :: proc(t: ^testing.T) {
	o := Task_Observation{want = 3}
	before := o
	digest: st.Digest
	digest[0] = 7
	task_observe(&o, 1, digest, nil)
	testing.expect(t, o == before)
	task_observe(nil, 1, digest, nil)
	record := rs.Record{}
	task_observe(nil, 2, digest, &record)
}

@(test)
task_time_is_a_budget_from_the_start :: proc(t: ^testing.T) {
	Row :: struct {now: u64, open: bool}
	header := rs.Header{start_ms = 915_279_093, deadline_ms = 300_000}
	for row in ([]Row{{915_279_092, false}, {915_279_093, true}, {915_579_092, true}, {915_579_093, false}, {915_579_094, false}, {299_999, false}}) {
		testing.expectf(t, task_in_time(header, row.now) == row.open, "at %d", row.now)
	}
	testing.expect(t, !task_in_time(rs.Header{start_ms = header.start_ms}, header.start_ms))
	testing.expect(t, task_in_time(rs.Header{start_ms = max(u64) - 2, deadline_ms = 4}, max(u64)))
}
