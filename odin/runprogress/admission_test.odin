#+test
package runprogress

import "core:testing"

@(private = "file")
Case :: struct {
	p: Rejected_Parent,
	c: Repair_Candidate,
	a: Repair_Authority,
	b: Repair_Bounds,
}

@(private = "file")
commit_of :: proc(v: u8) -> (d: Commit) {
	d[0] = v
	return
}

@(private = "file")
good :: proc() -> Case {
	return {
		p = {
			rejection = .Local_Overflow, effects = .None_Outstanding, body = commit_of(1),
			assembly = commit_of(2), input_rev = 3, frame_bytes = 200,
		},
		c = {body = commit_of(4), assembly = commit_of(5), input_rev = 7, frame_bytes = 150},
		a = {bound_grant = commit_of(9), supplied_grant = commit_of(9), consent = true, owner_ok = true},
		b = {
			final_limit = 160, scheduler_used = 1, step_limit = 4, step_ceiling = 6,
			max_replacements = 1, attempt = 1, max_attempts = 2, revision_room = true,
		},
	}
}

@(private = "file")
decide :: proc(k: Case) -> Repair_Decision {
	return admit_repair(k.p, k.c, k.a, k.b)
}

@(private = "file")
expect_deny :: proc(t: ^testing.T, k: Case, want: Repair_Deny, loc := #caller_location) {
	testing.expect_value(t, decide(k), Repair_Decision{want, 0}, loc = loc)
}

@(test)
repair_accepts_a_strictly_smaller_fitting_replacement :: proc(t: ^testing.T) {
	testing.expect_value(t, decide(good()), Repair_Decision{.None, 4})
	k := good()
	k.c.frame_bytes = k.b.final_limit
	testing.expect_value(t, decide(k), Repair_Decision{.None, 4})
}

@(test)
repair_denies_unchanged_equal_and_oversized_input :: proc(t: ^testing.T) {
	k := good()
	k.c.body = k.p.body
	expect_deny(t, k, .Same_Body)
	k = good()
	k.c.assembly = k.p.assembly
	expect_deny(t, k, .Same_Assembly)
	k = good()
	k.c.input_rev = k.p.input_rev
	expect_deny(t, k, .Same_Revision)
	k = good()
	k.c.frame_bytes = k.p.frame_bytes
	k.b.final_limit = k.p.frame_bytes
	expect_deny(t, k, .Not_Smaller)
	k = good()
	k.c.frame_bytes = k.b.final_limit + 1
	expect_deny(t, k, .Too_Large)
	k = good()
	k.b.final_limit = 0
	expect_deny(t, k, .Bad_Limit)
}

@(test)
repair_requires_a_definitive_parent :: proc(t: ^testing.T) {
	k := good()
	k.p.rejection = .None
	expect_deny(t, k, .Not_Rejected)
	k = good()
	k.p.launches = 1
	expect_deny(t, k, .Bad_Parent)

	k = good()
	k.p.rejection = .Provider_Refusal
	k.p.launches, k.p.stop_refused, k.p.terminal_evidence, k.p.cleanup_done = 1, true, true, true
	testing.expect_value(t, decide(k).deny, Repair_Deny.None)
	truncated := k
	truncated.p.stop_refused = false
	expect_deny(t, truncated, .Bad_Parent)
	partial := k
	partial.p.terminal_evidence = false
	expect_deny(t, partial, .Bad_Parent)
	unknown := k
	unknown.p.effects = .Unknown
	expect_deny(t, unknown, .Unsafe_Effects)
	k.p.repaired = true
	expect_deny(t, k, .Consumed)
}

@(test)
repair_requires_fresh_matching_authority :: proc(t: ^testing.T) {
	k := good()
	k.a.consent = false
	expect_deny(t, k, .No_Consent)
	k = good()
	k.a.supplied_grant = commit_of(8)
	expect_deny(t, k, .Grant)
	k = good()
	k.a.bound_grant, k.a.supplied_grant = {}, {}
	expect_deny(t, k, .Grant)
	k = good()
	k.a.owner_ok = false
	expect_deny(t, k, .Owner)
	k = good()
	k.a.revoked = true
	expect_deny(t, k, .Revoked)
	k = good()
	k.a.cancelled = true
	expect_deny(t, k, .Cancelled)
	k = good()
	k.a.expired = true
	expect_deny(t, k, .Expired)
}

@(test)
repair_charges_need_explicit_renewal_only_when_depleted :: proc(t: ^testing.T) {
	k := good()
	k.b.renewed_limit = 5
	expect_deny(t, k, .Unused_Renewal)

	k = good()
	k.b.scheduler_used = 4
	expect_deny(t, k, .Step_Limit)
	for bad in ([]u32{4, 7}) {
		k.b.renewed_limit = bad
		expect_deny(t, k, .Bad_Renewal)
	}
	k.b.renewed_limit = 5
	testing.expect_value(t, decide(k), Repair_Decision{.None, 5})
	k.b.monitor_charged = 1
	expect_deny(t, k, .Step_Limit)

	k = good()
	k.b.scheduler_used, k.b.monitor_charged = max(u64), 1
	expect_deny(t, k, .Step_Limit)
	k = good()
	k.b.scheduler_stopped, k.b.renewed_limit = true, 6
	expect_deny(t, k, .Scheduler_Stopped)
	k = good()
	k.b.allowance_used, k.b.scheduler_used, k.b.renewed_limit = 1, 4, 5
	expect_deny(t, k, .Allowance)
	k = good()
	k.b.attempt = 2
	expect_deny(t, k, .Attempts)
	k = good()
	k.b.revision_room = false
	expect_deny(t, k, .Revisions)
	k = good()
	k.b.step_ceiling = 3
	expect_deny(t, k, .Bad_Ceiling)
}

@(test)
repair_request_identity_returns_history_or_conflicts :: proc(t: ^testing.T) {
	none: Retry_Record
	done := Retry_Record{present = true, id = 7, head = 12, intent = commit_of(1)}
	testing.expect_value(t, classify_retry(none, 7, 12, commit_of(1)), Retry_Class.Fresh)
	testing.expect_value(t, classify_retry(done, 7, 12, commit_of(1)), Retry_Class.Duplicate)
	testing.expect_value(t, classify_retry(done, 7, 12, commit_of(2)), Retry_Class.Conflict)
	testing.expect_value(t, classify_retry(done, 7, 13, commit_of(1)), Retry_Class.Conflict)
	testing.expect_value(t, classify_retry(done, 8, 12, commit_of(1)), Retry_Class.Consumed)
	testing.expect_value(t, classify_retry(none, 0, 12, commit_of(1)), Retry_Class.Invalid)
}

@(test)
repair_rejects_each_missing_parent_and_input_fact :: proc(t: ^testing.T) {
	refused := good()
	refused.p.rejection = .Provider_Refusal
	refused.p.launches, refused.p.stop_refused, refused.p.terminal_evidence, refused.p.cleanup_done = 1, true, true, true
	k := refused
	k.p.launches = 0
	expect_deny(t, k, .Bad_Parent)
	k.p.launches = 2
	expect_deny(t, k, .Bad_Parent)
	k = refused
	k.p.cleanup_done = false
	expect_deny(t, k, .Bad_Parent)
	k = good()
	k.p.stop_refused = true
	expect_deny(t, k, .Bad_Parent)
	k = good()
	k.p.effects = .Reconciled
	testing.expect_value(t, decide(k).deny, Repair_Deny.None)

	for field in 0 ..< 4 {
		k = good()
		switch field {
		case 0:
			k.c.frame_bytes = 0
		case 1:
			k.c.input_rev = 0
		case 2:
			k.c.body = {}
		case 3:
			k.c.assembly = {}
		}
		expect_deny(t, k, .Empty)
	}
	k = good()
	k.b.final_limit = 262144
	testing.expect_value(t, decide(k).deny, Repair_Deny.None)
	k.b.final_limit = 262145
	expect_deny(t, k, .Bad_Limit)
	k = good()
	k.b.step_ceiling = 257
	expect_deny(t, k, .Bad_Ceiling)

	done := Retry_Record{present = true, id = 7, head = 12, intent = commit_of(1)}
	testing.expect_value(t, classify_retry(done, 7, 0, commit_of(1)), Retry_Class.Invalid)
	testing.expect_value(t, classify_retry(done, 7, 12, {}), Retry_Class.Invalid)
}

// The same vectors are checked by `decide` in proofs/PromptAdmission.lean.
@(test)
repair_boundary_vectors_match_the_lean_definition :: proc(t: ^testing.T) {
	Vector :: struct {
		new_frame, final_limit, used: u64,
		renewed: u32,
		accepted: bool,
	}
	vectors := [?]Vector {
		{150, 160, 1, 0, true},
		{160, 160, 1, 0, true},
		{161, 160, 1, 0, false},
		{199, 200, 1, 0, true},
		{200, 200, 1, 0, false},
		{150, 160, 1, 5, false},
		{150, 160, 4, 0, false},
		{150, 160, 4, 4, false},
		{150, 160, 4, 5, true},
		{150, 160, 4, 6, true},
		{150, 160, 4, 7, false},
		{150, 160, 5, 5, false},
	}
	for v, i in vectors {
		k := good()
		k.c.frame_bytes, k.b.final_limit = v.new_frame, v.final_limit
		k.b.scheduler_used, k.b.renewed_limit = v.used, v.renewed
		testing.expectf(t, (decide(k).deny == .None) == v.accepted, "vector %d", i)
	}
}
