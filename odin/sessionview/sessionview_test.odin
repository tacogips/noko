#+test
package sessionview

import "core:testing"

@(test)
grants_and_fields_are_exact :: proc(t: ^testing.T) {
	testing.expect_value(t, grant_of("family"), Grant.Family)
	testing.expect_value(t, grant_of("result"), Grant.Result)
	testing.expect_value(t, grant_of("progress"), Grant.Progress)
	for bad in ([]string{"", "Family", "all", "family ", "sessions"}) {
		testing.expect_value(t, grant_of(bad), Grant.None)
	}
	testing.expect_value(t, grant_field(.Family), "sessionFamily")
	testing.expect_value(t, grant_field(.Result), "sessionResult")
	testing.expect_value(t, grant_field(.Progress), "sessionProgress")
	testing.expect_value(t, grant_field(.None), "")
}

@(test)
admission_needs_every_part_and_the_granted_field :: proc(t: ^testing.T) {
	for g in ([]Grant{.Family, .Result, .Progress}) {
		full := Query_Ctx{true, true, true, true, grant_field(g)}
		testing.expect(t, admit(g, full))
		testing.expect(t, !admit(g, {false, true, true, true, grant_field(g)}))
		testing.expect(t, !admit(g, {true, false, true, true, grant_field(g)}))
		testing.expect(t, !admit(g, {true, true, false, true, grant_field(g)}))
		testing.expect(t, !admit(g, {true, true, true, false, grant_field(g)}))
		for other in ([]Grant{.Family, .Result, .Progress}) {
			if other == g { continue }
			testing.expect(t, !admit(g, {true, true, true, true, grant_field(other)}))
		}
	}
	testing.expect(t, !admit(.None, {true, true, true, true, ""}))
}

@(test)
reads_and_publication_are_single_and_typed :: proc(t: ^testing.T) {
	testing.expect(t, may_read(true, 0))
	testing.expect(t, !may_read(true, 1))
	testing.expect(t, !may_read(false, 0))
	testing.expect_value(t, publication(true, .Ok, true, 1), Publication.View)
	testing.expect_value(t, publication(true, .Stale, true, 1), Publication.Refusal)
	testing.expect_value(t, publication(true, .Ok, false, 1), Publication.None)
	testing.expect_value(t, publication(false, .Ok, true, 1), Publication.None)
	testing.expect_value(t, publication(true, .Ok, true, 0), Publication.None)
	testing.expect_value(t, publication(true, .Ok, true, 2), Publication.None)
	testing.expect_value(t, publication(true, .Missing, false, 1), Publication.None)
}

@(test)
codes_and_status_spellings_are_stable :: proc(t: ^testing.T) {
	names := [?]string{"OK", "MISSING", "CORRUPT", "MIXED", "STALE", "UNMONITORED", "POLICY", "UNSUPPORTED", "LIMIT", "IO"}
	for n, i in names { testing.expect_value(t, code_name(Code(i)), n) }
	testing.expect_value(t, result_status(""), "pending")
	testing.expect_value(t, result_status("succeeded"), "succeeded")
	for c in ([]string{"failed", "cancelled", "timeout", "stalled", "internal"}) {
		testing.expect_value(t, result_status(c), "failed")
	}
}
