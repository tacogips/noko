#+build darwin
package main

import "core:testing"
import jobs "../../../../odin/desktopjobs"

expect_full :: proc(t: ^testing.T, r: ^Replay, row: ^int, event: Event,
	want: jobs.Generation_Result) -> bool {
	out := apply_full(r, event, row^, sample_idle)
	row^ += 1
	return testing.expectf(t, out.result == want && !out.invalid && !out.unsupported,
		"installed %d, row %d, event %v: expected %v, got %v", r.installed, row^ - 1, event, want, out)
}

idle_inventory_prefix :: proc(t: ^testing.T, r: ^Replay, row: ^int, reference: u8,
	retain_phase: bool) -> bool {
	if !expect_full(t, r, row, {.Init, 0, 0}, {}) {return false}
	for i in 0..<reference {
		if !expect_full(t, r, row, {.Install, i, 0}, {.Accepted, .None}) {return false}
		if i == 0 && retain_phase {
			if !expect_full(t, r, row, {.Approve, 1, 1}, {.Approved, .None}) ||
			   !expect_full(t, r, row, {.Exec, 0, 0}, {.Accepted, .None}) ||
			   !expect_full(t, r, row, {.Challenge, 0, 0}, {.Accepted, .None}) ||
			   !expect_full(t, r, row, {.Elect, 0, 0}, {.Accepted, .None}) ||
			   !expect_full(t, r, row, {.Drain, 0, 0}, {.Stopping, .None}) ||
			   !expect_full(t, r, row, {.Join, 1, 0}, {.Joined, .None}) {return false}
		}
	}
	return true
}

@(test)
generation_replay_full_idle_discrepancies :: proc(t: ^testing.T) {
	cases := [?]struct {code: u8, fault: jobs.Generation_Fault}{
		{2, .Status}, {3, .Current}, {4, .Previous}, {5, .State}, {6, .Receipt},
		{7, .Run}, {8, .Workspace}, {9, .Install}, {10, .Home}, {18, .Lease},
		{20, .Tree}, {21, .Contents}, {22, .MacOS}, {23, .App_Inode}, {24, .App_Bytes},
		{25, .App_Metadata}, {26, .CLI_Inode}, {27, .CLI_Bytes}, {28, .CLI_Metadata},
		{29, .Members}, {31, .App_Path}, {34, .Original_App}, {37, .Original_CLI}, {40, .Sidecar},
		{41, .Storage}, {42, .Icon}, {43, .Plist},
	}
	delivery_ops := [?]Op{.Install, .Input_Write}
	for reference in u8(0)..=4 {
		for c in cases {
			retain_phase := c.code == 34 || c.code == 37
			if reference == 0 && retain_phase {continue}
			r: Replay
			row := 0
			if !idle_inventory_prefix(t, &r, &row, reference, retain_phase) {return}
			pre := jobs.generation_view(&r.guard)
			effects := r.effects
			out := apply_full(&r, {.Disturb, c.code, 0}, row, sample_idle)
			row += 1
			if !testing.expect(t, out.changed && out.observed == int(c.code)) {return}
			fault: jobs.Generation_Fault = .State if reference == 0 && c.code == 4 else c.fault
			for op in delivery_ops {
				if !expect_full(t, &r, &row, {op, reference, 0}, {.Refused, fault}) {return}
				testing.expect_value(t, r.installed, int(reference))
				testing.expect_value(t, r.drift, int(c.code))
			}
			if !expect_full(t, &r, &row, {.Reconcile, 0, 0}, {.Refused, .Recovery_Review}) {return}
			testing.expect_value(t, r.drift, int(c.code))
			if !expect_full(t, &r, &row, {.Reconcile, 1, 1}, {.Reconciled, fault}) {return}
			testing.expect_value(t, r.drift, 0)
			testing.expect_value(t, jobs.generation_view(&r.guard), pre)
			testing.expect_value(t, r.effects, effects)
			testing.expect_value(t, r.baseline, pin_for(int(reference)))
			testing.expect(t, r.physical == observation_for(int(reference), {}))
			if !expect_full(t, &r, &row, {.Input_Write, reference, 0}, {.Accepted, .None}) {return}
			decision: jobs.Generation_Decision = .Refused if reference == 4 else .Accepted
			if !expect_full(t, &r, &row, {.Install, reference, 0}, {decision, .None}) {return}
			testing.expect_value(t, r.installed, min(int(reference) + 1, 4))
		}
	}
}

@(test)
generation_replay_idle_recovery_requires_complete_independent_evidence :: proc(t: ^testing.T) {
	r: Replay
	row := 0
	if !idle_inventory_prefix(t, &r, &row, 4, false) {return}
	out := apply_full(&r, {.Install, 4, 0}, row, nil)
	testing.expect(t, out.unsupported && !out.invalid)
	testing.expect_value(t, out.result, jobs.Generation_Result{.Refused, .Status})
	testing.expect_value(t, r.installed, 4)

	recovered := pin_for(4)
	repaired := observation_for(4, {})
	before_physical := observation_for(4, {})
	damage(&before_physical, 18)
	before := sample_idle(&before_physical)
	after := sample_idle(&repaired)
	review := jobs.Generation_Review{recovered.status.receipt, recovered.status.receipt, {0 = 1}}
	testing.expect_value(t, jobs.generation_reconcile_idle(&r.guard, &r.baseline, nil, &recovered, &after, &review),
		jobs.Generation_Result{.Refused, .Status})
	wrong_review := review
	wrong_review.retained = pin_for(0).status.receipt
	testing.expect_value(t, jobs.generation_reconcile_idle(&r.guard, &r.baseline, &before, &recovered, &after, &wrong_review),
		jobs.Generation_Result{.Refused, .Recovery_Review})
	// The clean removal receipt is still the same, but its supposed fresh
	// after-walk has residual file evidence for a member of absent Current.
	dirty := after
	damage(&dirty.physical, 41)
	testing.expect_value(t, jobs.generation_reconcile_idle(&r.guard, &r.baseline, &before, &recovered, &dirty, &review),
		jobs.Generation_Result{.Refused, .Storage})
	testing.expect_value(t, jobs.generation_reconcile_idle(&r.guard, &r.baseline, &before, &recovered, &after, &review),
		jobs.Generation_Result{.Reconciled, .Lease})
	testing.expect_value(t, jobs.generation_view(&r.guard), jobs.Generation_View{})
}

@(test)
generation_replay_idle_recovery_preserves_attached_session_until_fresh_approval :: proc(t: ^testing.T) {
	r: Replay
	row := 0
	if !idle_inventory_prefix(t, &r, &row, 1, false) ||
	   !expect_full(t, &r, &row, {.Approve, 1, 1}, {.Approved, .None}) ||
	   !expect_full(t, &r, &row, {.Exec, 0, 0}, {.Accepted, .None}) ||
	   !expect_full(t, &r, &row, {.Challenge, 0, 0}, {.Accepted, .None}) ||
	   !expect_full(t, &r, &row, {.Elect, 1, 0}, {.Attached, .None}) ||
	   !expect_full(t, &r, &row, {.Join, 1, 0}, {.Reconcile_Required, .None}) ||
	   !expect_full(t, &r, &row, {.Reconcile, 1, 0}, {.Refused, .Incumbent}) {return}

	before_physical := observation_for(1, {})
	after_physical := observation_for(1, {})
	before := sample_idle(&before_physical)
	after := sample_idle(&after_physical)
	recovered := pin_for(1)
	incumbent := jobs.Generation_Incumbent_Exit{INCUMBENT, true}
	incumbent.observed.birth += 1
	testing.expect_value(t, jobs.generation_reconcile_idle(&r.guard, &r.baseline, &before,
		&recovered, &after, &r.frozen.review, incumbent), jobs.Generation_Result{.Refused, .Incumbent})
	old := jobs.generation_view(&r.guard)
	if !expect_full(t, &r, &row, {.Reconcile, 1, 1}, {.Reconciled, .None}) {return}
	old.life, old.reconciled = .Available, true
	testing.expect_value(t, jobs.generation_view(&r.guard), old)
	testing.expect(t, old.attached && old.fenced)
	if !expect_full(t, &r, &row, {.Install, 1, 0}, {.Accepted, .None}) ||
	   !expect_full(t, &r, &row, {.Approve, 2, 1}, {.Refused, .Current}) ||
	   !expect_full(t, &r, &row, {.Approve, 2, 2}, {.Approved, .None}) {return}
	fresh := jobs.generation_view(&r.guard)
	testing.expect(t, fresh.fresh && !fresh.attached && !fresh.reconciled && !fresh.fenced)
	testing.expect(t, fresh.session != old.session && fresh.owner != old.owner)
	testing.expect_value(t, fresh.receipt, pin_for(2).status.receipt)
	observed := observation_for(2, fresh.owner)
	testing.expect_value(t, jobs.generation_exec(&r.guard, old.session, &observed),
		jobs.Generation_Result{.Refused, .Nonce})
	testing.expect_value(t, jobs.generation_view(&r.guard), fresh)
}

@(test)
generation_replay_rejects_stale_equal_current_in_both_directions :: proc(t: ^testing.T) {
	references := [?]u8{1, 3}
	for installed in references {
		r: Replay
		row := 0
		if !idle_inventory_prefix(t, &r, &row, installed, false) {return}
		selected: u8 = 1 if installed == 3 else 3
		out := apply_full(&r, {.Approve, 1, selected}, row, sample_idle)
		testing.expect_value(t, out.result, jobs.Generation_Result{.Refused, .Previous})
		testing.expect_value(t, out.observed, 5)
		testing.expect_value(t, jobs.generation_view(&r.guard), jobs.Generation_View{})
		testing.expect_value(t, r.baseline, pin_for(int(installed)))
	}
}
