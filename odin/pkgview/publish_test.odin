#+test
package pkgview

import "core:testing"

@(test)
only_complete_current_evidence_commits :: proc(t: ^testing.T) {
	good := Publication {
		kind = .Pack, valid = true, staged = true, flushed = true,
		captured = "g1", current = "g1",
	}
	expect :: proc(t: ^testing.T, p: Publication, outcome: Publish_Outcome, reason: Publish_Reason) {
		got, why := decide_publish(p)
		testing.expect_value(t, got, outcome)
		testing.expect_value(t, why, reason)
	}
	expect(t, good, .Committed, .None)
	p := good
	p.current = "g2"
	expect(t, p, .Refused, .Stale_Inputs)
	p = good
	p.destination = "other"
	expect(t, p, .Refused, .Stale_Destination)
	p = good
	p.expected_destination, p.destination = "d", "d"
	expect(t, p, .Refused, .Exists)
	p.overwrite = true
	expect(t, p, .Committed, .None)
	p = good
	p.cancelled = true
	expect(t, p, .Refused, .Cancelled)
	p = good
	p.flushed = false
	expect(t, p, .Refused, .Not_Flushed)
	p = good
	p.check = true
	expect(t, p, .Checked, .None)
	p.kind = .Index_File
	expect(t, p, .Refused, .Stale_Index)
	p = good
	p.kind, p.identical = .Index_Default, true
	expect(t, p, .Unchanged, .None)
}
