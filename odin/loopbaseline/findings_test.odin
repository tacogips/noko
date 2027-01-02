#+test
package loopbaseline

import "core:testing"
import rp "../reviewpersist"

@(private = "file")
rejected_twice :: proc() -> (e: Evidence) {
	e.id, e.revision, e.n_gates = 1, 3, 3
	e.gates[0] = {.Rejected, 2, 2}
	e.gates[1] = {.Passed, 2, 5}
	e.gates[2] = {.Rejected, 2, 8}
	return
}

@(test)
findings_keep_visit_order_duplicates_and_combined_filters :: proc(t: ^testing.T) {
	evidence := rejected_twice()
	first := []rp.Finding{{rule = "a", severity = .High}, {rule = "b", severity = .Low}}
	second := []rp.Finding{{rule = "a", severity = .High}}
	groups := []Finding_Group{{2, 2, first}, {2, 8, second}}
	out: [3]Finding_Ref
	n, reason := select_findings(&evidence, groups, {}, out[:])
	testing.expect_value(t, reason, Finding_Reason.None)
	testing.expect_value(t, n, 3)
	testing.expect_value(t, out, [3]Finding_Ref{{0, 0}, {0, 1}, {1, 0}})
	n, reason = select_findings(&evidence, groups, {gate = .Review, severity = .High}, out[:])
	testing.expect(t, reason == .None && n == 2 && out[0] == {0, 0} && out[1] == {1, 0})
	for filter in ([]Finding_Filter{{gate = .Accept}, {severity = .Critical}, {gate = .Accept, severity = .High}}) {
		n, reason = select_findings(&evidence, groups, filter, out[:])
		testing.expect(t, reason == .None && n == 0)
	}
	empty: Evidence
	empty.id, empty.revision = 1, 3
	n, reason = select_findings(&empty, nil, {}, nil)
	testing.expect(t, reason == .None && n == 0)
}

@(test)
findings_refuse_unbound_or_invalid_sets_under_every_filter :: proc(t: ^testing.T) {
	evidence := rejected_twice()
	good := []rp.Finding{{rule = "a", severity = .High}}
	bad := []rp.Finding{{rule = "a", severity = .Invalid}}
	out: [4]Finding_Ref
	cases := []struct {
		groups: []Finding_Group,
		want:   Finding_Reason,
	}{
		{{{2, 2, good}}, .Missing_Set},
		{{{2, 2, good}, {2, 7, good}}, .Misbound_Set},
		{{{2, 2, good}, {9, 8, good}}, .Misbound_Set},
		{{{2, 2, good}, {2, 8, {}}}, .Invalid_Set},
		{{{2, 2, good}, {2, 8, bad}}, .Invalid_Set},
		{{{2, 2, good}, {2, 8, good}, {2, 11, good}}, .Extra_Set},
	}
	for c in cases {
		for filter in ([]Finding_Filter{{}, {gate = .Accept}, {severity = .Low}}) {
			n, reason := select_findings(&evidence, c.groups, filter, out[:])
			testing.expect_value(t, reason, c.want)
			testing.expect_value(t, n, 0)
		}
	}
	testing.expect_value(t, publish_findings(.None, true), Finding_Reason.None)
	testing.expect_value(t, publish_findings(.None, false), Finding_Reason.Not_Confirmed)
	testing.expect_value(t, publish_findings(.Missing_Set, true), Finding_Reason.Missing_Set)
}
