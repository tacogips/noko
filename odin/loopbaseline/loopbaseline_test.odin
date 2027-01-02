#+test
package loopbaseline

import "core:testing"
import lv "../loopviews"

@(private = "file")
sample :: proc(id: u64, decisions: []lv.Decision, steps: []u32) -> (e: Evidence) {
	e.id, e.revision, e.n_gates = id, 3, len(decisions)
	e.contract.definition[0] = 1
	for d, i in decisions { e.gates[i] = {d, steps[i], u32(i + 1)} }
	return
}

@(test)
last_baseline_occurrence_and_no_cancellation :: proc(t: ^testing.T) {
	base := sample(1, []lv.Decision{.Rejected, .Passed}, []u32{2, 2})
	worse := sample(2, []lv.Decision{.Rejected, .Passed}, []u32{2, 2})
	out: Comparison
	testing.expect_value(t, compare(&base, &worse, &out), Reason.None)
	// The last old occurrence passed, so the earlier rejection is a regression
	// and the later pass cannot cancel it.
	testing.expect_value(t, out, Comparison{2, true})
	better := sample(3, []lv.Decision{.Passed}, []u32{2})
	testing.expect_value(t, compare(&worse, &better, &out), Reason.None)
	testing.expect_value(t, out, Comparison{1, false})
}

@(test)
partial_disjoint_and_contract_refusals :: proc(t: ^testing.T) {
	base := sample(1, []lv.Decision{.Passed, .Accepted}, []u32{2, 4})
	partial := sample(2, []lv.Decision{.Rejected, .Passed}, []u32{2, 9})
	out: Comparison
	testing.expect_value(t, compare(&base, &partial, &out), Reason.None)
	testing.expect_value(t, out, Comparison{1, true})
	disjoint := sample(2, []lv.Decision{.Passed}, []u32{9})
	testing.expect_value(t, compare(&base, &disjoint, &out), Reason.No_Match)
	testing.expect_value(t, out, Comparison{})
	other := partial
	other.contract.max_equal = 7
	testing.expect_value(t, compare(&base, &other, &out), Reason.Contract_Mismatch)
	invalid := partial
	invalid.gates[0].decision = lv.Decision(9)
	testing.expect_value(t, compare(&base, &invalid, &out), Reason.Invalid_Input)
}

@(test)
writes_keep_force_generation_and_evidence :: proc(t: ^testing.T) {
	first := sample(1, []lv.Decision{.Passed}, []u32{2})
	second := sample(2, []lv.Decision{.Passed}, []u32{2})
	row, next: Row
	note: Note
	testing.expect(t, note_set(&note, " a \"note\"\n"))
	changed, reason := plan_write(.Set, false, 0, &row, nil, &first, &note, &next)
	testing.expect(t, changed && reason == .None && next.generation == 1 && next.present)
	row = next
	_, reason = plan_write(.Set, false, 1, &row, &first, &second, &note, &next)
	testing.expect_value(t, reason, Reason.Exists)
	testing.expect_value(t, next, Row{})
	_, reason = plan_write(.Set, true, 0, &row, &first, &second, &note, &next)
	testing.expect_value(t, reason, Reason.Stale_State)
	stale := first
	stale.revision = 4
	_, reason = plan_write(.Set, true, 1, &row, &stale, &second, &note, &next)
	testing.expect_value(t, reason, Reason.Stale_Grant)
	_, reason = plan_write(.Clear, false, 1, &row, nil, nil, nil, &next)
	testing.expect_value(t, reason, Reason.Grant_Missing)
	changed, reason = plan_write(.Clear, false, 1, &row, &first, nil, nil, &next)
	testing.expect(t, changed && reason == .None && !next.present && next.generation == 2)
	row = next
	changed, reason = plan_write(.Clear, false, 2, &row, nil, nil, nil, &next)
	testing.expect(t, !changed && reason == .None && next == row)
	empty := sample(3, []lv.Decision{}, []u32{})
	_, reason = plan_write(.Set, true, 2, &row, nil, &empty, &note, &next)
	testing.expect_value(t, reason, Reason.No_Gates)
	row.generation = MAX_GENERATION
	_, reason = plan_write(.Set, false, MAX_GENERATION, &row, nil, &first, &note, &next)
	testing.expect_value(t, reason, Reason.Generation_Exhausted)
	testing.expect_value(t, commit_gate(0, true), Reason.Stale_State)
	testing.expect_value(t, commit_gate(1, false), Reason.Not_Confirmed)
}

@(test)
authority_is_exact_and_selection_is_explicit :: proc(t: ^testing.T) {
	testing.expect_value(t, demand_exact([]u64{7, 8}, 7, 8), Reason.None)
	testing.expect_value(t, demand_exact([]u64{7}, 7, 7), Reason.None)
	testing.expect_value(t, demand_exact([]u64{}, 0, 0), Reason.None)
	testing.expect_value(t, demand_exact([]u64{7}, 0, 0), Reason.Grant_Unused)
	testing.expect_value(t, demand_exact([]u64{8}, 7, 8), Reason.Grant_Missing)
	testing.expect_value(t, demand_exact([]u64{7, 7}, 7, 0), Reason.Invalid_Input)
	candidate, reason := select_candidate([]u64{9, 7}, 7)
	testing.expect(t, candidate == 9 && reason == .None)
	_, reason = select_candidate([]u64{7}, 7)
	testing.expect_value(t, reason, Reason.No_Candidate)
	_, reason = select_candidate([]u64{7, 8, 9}, 7)
	testing.expect_value(t, reason, Reason.Ambiguous)
	_, reason = select_candidate([]u64{8}, 7)
	testing.expect_value(t, reason, Reason.Grant_Missing)
	_, reason = select_candidate([]u64{}, 0)
	testing.expect_value(t, reason, Reason.No_Baseline)
	testing.expect_value(t, regress_exit(.No_Baseline, false), 4)
	testing.expect_value(t, regress_exit(.None, true), 3)
	testing.expect_value(t, regress_exit(.No_Match, false), 1)
}
