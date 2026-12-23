package runprogress

// Pure decision for one explicit repair of a rejected monitored prompt (RC3).
// The host fills every fact from committed state and from this request. Live
// admission and replay must share this predicate. No prompt, output, grant
// string or path crosses this boundary.

import fr "../flowrun"
import rc "../recovery"

Commit :: [32]u8

Rejection :: enum u8 {None, Local_Overflow, Provider_Refusal}

// The last closed attempt.
Rejected_Parent :: struct {
	rejection: Rejection,
	stop_refused: bool, // the exact adapter stop class was Refused
	repaired: bool, // a successor was already reserved for this parent
	launches: u32,
	effects: rc.Effects_State,
	cleanup_done, terminal_evidence: bool,
	body, assembly: Commit,
	input_rev, frame_bytes: u64,
}

// The measured replacement. The body commitment excludes the handover line.
Repair_Candidate :: struct {
	body, assembly: Commit,
	input_rev, frame_bytes: u64,
}

Repair_Authority :: struct {
	bound_grant, supplied_grant: Commit,
	consent, owner_ok, revoked, cancelled, expired: bool,
}

Repair_Bounds :: struct {
	final_limit: u64,
	scheduler_used, monitor_charged: u64,
	step_limit, step_ceiling: u32,
	renewed_limit: u32, // zero when no renewal was supplied
	scheduler_stopped: bool, // terminal scheduler Step_Limit
	allowance_used, max_replacements: u32,
	attempt, max_attempts: u64,
	revision_room: bool,
}

Repair_Deny :: enum u8 {
	None, Bad_Limit, Not_Rejected, Bad_Parent, Unsafe_Effects, Consumed,
	Empty, Same_Body, Same_Assembly, Same_Revision, Not_Smaller, Too_Large,
	No_Consent, Grant, Owner, Revoked, Cancelled, Expired,
	Scheduler_Stopped, Allowance, Attempts, Revisions, Bad_Ceiling,
	Step_Limit, Bad_Renewal, Unused_Renewal,
}

Repair_Decision :: struct {
	deny: Repair_Deny,
	charge_limit: u32, // effective limit to seal, zero on denial
}

@(private)
parent_deny :: proc(p: Rejected_Parent) -> Repair_Deny {
	switch p.rejection {
	case .None:
		return .Not_Rejected
	case .Local_Overflow:
		if p.launches != 0 || p.stop_refused {return .Bad_Parent}
	case .Provider_Refusal:
		// The shared Provider_Refused class also covers truncation.
		if p.launches != 1 || !p.stop_refused || !p.terminal_evidence || !p.cleanup_done {return .Bad_Parent}
	}
	if p.effects != .None_Outstanding && p.effects != .Reconciled {return .Unsafe_Effects}
	if p.repaired {return .Consumed}
	return .None
}

@(private)
input_deny :: proc(p: Rejected_Parent, c: Repair_Candidate, limit: u64) -> Repair_Deny {
	if c.frame_bytes == 0 || c.input_rev == 0 || c.body == (Commit{}) || c.assembly == (Commit{}) {return .Empty}
	if c.body == p.body {return .Same_Body}
	if c.assembly == p.assembly {return .Same_Assembly}
	if c.input_rev == p.input_rev {return .Same_Revision}
	if c.frame_bytes >= p.frame_bytes {return .Not_Smaller}
	if c.frame_bytes > limit {return .Too_Large}
	return .None
}

@(private)
authority_deny :: proc(a: Repair_Authority) -> Repair_Deny {
	if a.cancelled {return .Cancelled}
	if a.expired {return .Expired}
	if !a.owner_ok {return .Owner}
	if a.revoked {return .Revoked}
	if !a.consent {return .No_Consent}
	if a.bound_grant == (Commit{}) || a.supplied_grant != a.bound_grant {return .Grant}
	return .None
}

// The header limit stays immutable. A higher charge limit permits only the one
// extra monitored charge and only when the header limit is depleted.
@(private)
charge_decision :: proc(b: Repair_Bounds) -> Repair_Decision {
	if b.scheduler_stopped {return {.Scheduler_Stopped, 0}}
	if b.allowance_used >= b.max_replacements {return {.Allowance, 0}}
	if b.attempt >= b.max_attempts {return {.Attempts, 0}}
	if !b.revision_room {return {.Revisions, 0}}
	if b.step_limit == 0 || b.step_ceiling < b.step_limit || b.step_ceiling > u32(fr.MAX_BUDGET) {
		return {.Bad_Ceiling, 0}
	}
	if b.scheduler_used > max(u64) - b.monitor_charged {return {.Step_Limit, 0}}
	used := b.scheduler_used + b.monitor_charged
	if used < u64(b.step_limit) {
		if b.renewed_limit != 0 {return {.Unused_Renewal, 0}}
		return {.None, b.step_limit}
	}
	if b.renewed_limit == 0 {return {.Step_Limit, 0}}
	if b.renewed_limit <= b.step_limit || b.renewed_limit > b.step_ceiling {return {.Bad_Renewal, 0}}
	if used >= u64(b.renewed_limit) {return {.Step_Limit, 0}}
	return {.None, b.renewed_limit}
}

admit_repair :: proc(p: Rejected_Parent, c: Repair_Candidate, a: Repair_Authority, b: Repair_Bounds) -> Repair_Decision {
	if b.final_limit == 0 || b.final_limit > rc.DEFAULT_FINAL_BYTES {return {.Bad_Limit, 0}}
	if d := parent_deny(p); d != .None {return {d, 0}}
	if d := authority_deny(a); d != .None {return {d, 0}}
	if d := input_deny(p, c, b.final_limit); d != .None {return {d, 0}}
	return charge_decision(b)
}

// A committed retry request. Identity is the request id, the selected head and
// a commitment over the whole intent.
Retry_Record :: struct {
	present: bool,
	id, head: u64,
	intent: Commit,
}

Retry_Class :: enum u8 {Fresh, Duplicate, Conflict, Consumed, Invalid}

// Runs before the stale-head check so an authenticated repeat returns history.
// A new id cannot bypass a consumed parent.
classify_retry :: proc(committed: Retry_Record, id, head: u64, intent: Commit) -> Retry_Class {
	if id == 0 || head == 0 || intent == (Commit{}) {return .Invalid}
	if !committed.present {return .Fresh}
	if committed.id != id {return .Consumed}
	if committed.head != head || committed.intent != intent {return .Conflict}
	return .Duplicate
}
