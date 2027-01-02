#+test
package gitstep

import "core:testing"

// Every row of section 8 of the design, written out as literals.
@(test)
decision_tables :: proc(t: ^testing.T) {
	Commit_Row :: struct {s: Seen, want: Before_Commit}
	before := [?]Commit_Row{
		{{scan_ok = false}, .Refuse},
		{{scan_ok = false, repeated = true}, .Lost},
		{{scan_ok = true, elsewhere = true}, .Lost},
		{{scan_ok = true, elsewhere = true, entry = true, contained = true, at_tip = true}, .Lost},
		{{scan_ok = true}, .Prepare},
		{{scan_ok = true, repeated = true}, .Prepare},
		{{scan_ok = true, entry = true, contained = true, at_tip = true}, .Sync},
		{{scan_ok = true, entry = true, contained = true}, .Done},
		{{scan_ok = true, entry = true, tip_is_parent = true}, .Prepare},
		{{scan_ok = true, entry = true}, .Lost},
	}
	for row, i in before {
		testing.expectf(t, before_commit(row.s) == row.want, "before_commit row %d", i)
	}
	Update_Row :: struct {u: Updated, want: After_Update}
	after := [?]Update_Row{
		{{observed = false, tip_is_candidate = true}, .Lost},
		{{observed = true, tip_is_candidate = true, own_contained = true, own_at_tip = true}, .Sync_Candidate},
		{{observed = true, own_contained = true, own_at_tip = true, update_failed = true}, .Sync_Own},
		{{observed = true, own_contained = true}, .Done_Own},
		{{observed = true, update_failed = true, tip_is_parent = true}, .Ref_Update},
		{{observed = true, update_failed = true}, .Moved},
		{{observed = true, tip_is_parent = true}, .Lost},
		{{observed = true}, .Lost},
	}
	for row, i in after {
		testing.expectf(t, after_update(row.u) == row.want, "after_update row %d", i)
	}
	Push_Row :: struct {tip: Remote_Tip, first, repeated: Before_Push}
	sends := [?]Push_Row{
		{.Commit, .Already, .Already},
		{.Parent, .Send, .Send},
		{.Missing, .Diverged, .Lost},
		{.Other, .Diverged, .Lost},
		{.Unreadable, .Unreachable, .Lost},
	}
	for row in sends {
		testing.expectf(t, before_push(row.tip, false) == row.first, "first %v", row.tip)
		testing.expectf(t, before_push(row.tip, true) == row.repeated, "repeated %v", row.tip)
	}
	Sent_Row :: struct {tip: Remote_Tip, ok, failed: After_Push}
	sent := [?]Sent_Row{
		{.Commit, .Pushed, .Pushed},
		{.Parent, .Lost, .Rejected},
		{.Missing, .Lost, .Lost},
		{.Other, .Lost, .Lost},
		{.Unreadable, .Lost, .Lost},
	}
	for row in sent {
		testing.expectf(t, after_push(row.tip, true) == row.ok, "succeeded %v", row.tip)
		testing.expectf(t, after_push(row.tip, false) == row.failed, "failed %v", row.tip)
	}
	testing.expect(t, push_allowed(true, true))
	testing.expect(t, !push_allowed(true, false))
	testing.expect(t, !push_allowed(false, true))
	testing.expect(t, !push_allowed(false, false))
}
