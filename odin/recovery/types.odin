// Package recovery is the standalone production decision contract for RC3
// (prompt overflow during stall recovery) and R3 (stall recovery). It owns no
// clock, queue, worker, grant, publication, storage or scheduler. The host
// serializes samples and ingress, commits each prepared decision to runstore,
// and only then performs the single proposed effect. See
// impl-plans/noko-recovery/design.md and implementation.md.
package recovery

import fr "../flowrun"
import rs "../runstate"

MAX_REQUESTS :: 64
MAX_ATTEMPTS :: 33
MAX_NUDGES :: 32
MAX_CAP :: 32
// The last receipts are reserved so stops and settlement stay possible after
// admissions are refused.
SETTLE_RESERVE :: 8
DEFAULT_FINAL_BYTES :: 262144
MAX_FINAL_BYTES :: 1 << 26
MAX_REVISION :: max(u64) - 1
INIT_REVISION :: 1

Strategy :: enum u8 {Nudge, Rerun}
Toggle :: enum u8 {Unset, Enabled, Disabled}

Field :: struct {
	set: bool,
	value: u64,
}

// One configuration layer. Resolution is request, step, node, workflow, then
// the built-in D18 defaults, per field.
Layer :: struct {
	monitoring: Toggle,
	check_s, stall_s, grace_s, max_nudges, max_replacements, final_limit: Field,
	strategy_set: bool,
	strategy: Strategy,
}

Policy :: struct {
	enabled: bool,
	check_ms, stall_ms, grace_ms: u64,
	strategy: Strategy,
	max_nudges, max_replacements: u32,
	final_limit: u64,
}

Policy_Status :: enum u8 {Ok, Zero_Interval, Check_After_Stall, Overflow, Cap_Too_Large, Bad_Limit}

Op :: enum u8 {
	None, Claim, Retry, Start, Heartbeat, Progress, Tick,
	Nudge_Result, Complete, Stop_Confirmed, Usage,
}

Mode :: enum u8 {Initial, Rerun, Handover, Explicit}
Phase :: enum u8 {None, Claimed, Started, Stopping, Fenced, Closed}
Next :: enum u8 {None, Rerun, Handover, Explicit}

Result_Kind :: enum u8 {
	Pending, Succeeded, Failed, Cancelled, Timeout, Internal,
	Local_Overflow, Provider_Overflow, Stalled, Fenced,
}

Cause :: enum u8 {None, Succeeded, Cancelled, Timeout, Stalled, Uncertain, Exhausted, Internal}
Stop_Reason :: enum u8 {None, Stall, Cancelled, Deadline, Uncertain}
Progress_Kind :: enum u8 {None, Tool, Output, Workspace}
Outcome :: enum u8 {None, Success, Failed, Cancelled, Timeout, Internal, Refused}
Nudge_Result :: enum u8 {None, Delivered, Failed, Unknown}
Nudge_State :: enum u8 {Free, Claimed, Delivered, Failed, Answered}
Usage_State :: enum u8 {Pending, Unreported, Reported}
Session_State :: enum u8 {Absent, Live_Conversational, Live_Other, Ended}
Effects_State :: enum u8 {Unknown, None_Outstanding, Reconciled}

// Scoped evidence for one new effect. Every binding is checked against the
// request and the authoritative view. There is no acceptance bit.
Auth :: struct {
	request: u64,
	key: rs.Key,
	input_rev: u64,
	route: u32,
	revision: u64,
	grant_ref, charge_ref: u64,
	units: u32,
	limit: u32,
}

Cost :: struct {
	present: bool,
	units: u64,
}

// Closed request. Fields not used by the operation must be zero. No field
// carries prompt text, credentials or a freeform response.
Request :: struct {
	id: u64,
	op: Op,
	key, parent: rs.Key,
	seq: u64,
	input_rev, final_bytes: u64,
	auth: Auth,
	progress: Progress_Kind,
	outcome: Outcome,
	nudge: Nudge_Result,
	ordinal: u32,
	cost: Cost,
}

Session :: struct {
	state: Session_State,
	bound: u64,
}

Teardown :: struct {
	key: rs.Key,
	exited, joined, retired: bool,
	effects: Effects_State,
}

Prior :: struct {
	gate: ^fr.Review_Gate,
	sched: ^fr.Sched,
}

// Authoritative host view, sampled at the moment of the decision.
View :: struct {
	identity: rs.Identity,
	head_revision: u64,
	route: u32,
	sched: ^fr.Sched,
	active: []rs.Active,
	session: Session,
	teardown: Teardown,
	prior: Prior,
	retry_delay_ms: u64,
}

Effect_Kind :: enum u8 {None, Launch, Send_Nudge, Stop_Attempt}

Effect :: struct {
	kind: Effect_Kind,
	key: rs.Key,
	ordinal: u32,
	mode: Mode,
	input_rev, final_bytes: u64,
	reason: Stop_Reason,
}

Status :: enum u8 {
	Applied, Idle, Duplicate, Conflict, Invalid, Stale_Identity, Stale_Revision,
	Stale_Key, Bad_Sequence, Capacity, Denied, Frozen, Late, Superseded, Latched,
}

Reason :: enum u8 {
	None, Malformed, Empty_Assembly, Local_Overflow, Provider_Overflow, No_Reservation,
	Wrong_Scope, Not_Fresh, Auth_Binding, Auth_Reused, Auth_Units, Step_Limit,
	Allowance, Cap, Session, Delay, Gate, Not_Started, Not_Smaller, Same_Input,
	Teardown, Late_Result, Usage_Conflict, Usage_Overflow, Cancelled, Deadline,
	Clock, Uncertain, Stalled, Closed, Revision_Limit, Request_Capacity, Attempt_Capacity,
	Not_Retryable, Monitoring_Off,
}

Result :: struct {
	status: Status,
	reason: Reason,
	committed: bool,
	cause: Cause,
	receipt: u32, // one-based receipt index, zero when none
	revision: u64,
	effect: Effect,
	original: Status, // set for Duplicate
	prior_effect: Effect, // information only
	delay_ms: u64,
	park: bool,
}

Receipt :: struct {
	id: u64,
	intent: Request,
	revision: u64,
	status: Status,
	reason: Reason,
	effect: Effect,
	attempt: u32,
}

Nudge :: struct {
	ordinal: u32,
	state: Nudge_State,
	claim_ms, delivery_ms, epoch: u64,
	grant_ref, charge_ref: u64,
}

Attempt :: struct {
	key: rs.Key,
	mode: Mode,
	phase: Phase,
	result: Result_Kind,
	input_rev, final_bytes: u64,
	grant_ref, charge_ref: u64,
	claim_ms, start_ms, last_progress_ms, last_heartbeat_ms, last_seq, epoch: u64,
	launches, nudges, late_results: u32,
	stop: Stop_Reason,
	plan: Next,
	usage: Usage_State,
	units: u64,
}

Engine :: struct {
	ready: bool,
	header: rs.Header,
	first: rs.Key,
	policy: Policy,
	digest: [32]u8,
	revision, head, last_ms: u64,
	cause: Cause,
	next: Next,
	allowance_used: u32,
	attempt_n, receipt_n: u32,
	attempts: [MAX_ATTEMPTS]Attempt,
	receipts: [MAX_REQUESTS]Receipt,
	nudges: [MAX_ATTEMPTS][MAX_NUDGES]Nudge,
}

Init_Status :: enum u8 {Ok, Bad_Header, Bad_Policy, Bad_Key, Bad_Time, Bad_Target}

Totals :: struct {
	launches, local_overflows, provider_overflows: u32,
	reported_n, zero_n, unreported_n, pending_n: u32,
	units: u64,
	overflow: bool,
}

Summary :: struct {
	cause: Cause,
	next: Next,
	revision, head, last_ms: u64,
	attempts, receipts, allowance_used, allowance_left: u32,
	live: int, // attempt index or -1
	totals: Totals,
}
