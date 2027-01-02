// Package specialist holds the pure decisions of the specialist job lifecycle.
// It reads no host state. See docs/migration/noko-cli-specialist-lifecycle.md.
package specialist

import "core:strings"

Task_State :: enum {
	Queued,
	Running,
	Needs_Clarification,
	Cancel_Requested,
	Completed,
	Failed,
	Cancelled,
}

STATE_NAMES := [Task_State]string {
	.Queued              = "queued",
	.Running             = "running",
	.Needs_Clarification = "needs_clarification",
	.Cancel_Requested    = "cancel_requested",
	.Completed           = "completed",
	.Failed              = "failed",
	.Cancelled           = "cancelled",
}

state_name :: proc(state: Task_State) -> string {
	return STATE_NAMES[state]
}

parse_state :: proc(text: string) -> (Task_State, bool) {
	for name, state in STATE_NAMES {
		if name == text {return state, true}
	}
	return .Queued, false
}

// Counters never wrap.
next_version :: proc(version: i64) -> (i64, bool) {
	if version < 0 || version == max(i64) {return 0, false}
	return version + 1, true
}

Intake :: enum {
	Create,
	Reuse,
	Conflict,
}

intake_decide :: proc(exists, same_request: bool) -> Intake {
	if !exists {return .Create}
	return .Reuse if same_request else .Conflict
}

// Only active work can be asked to stop.
cancel_admit :: proc(state: Task_State) -> bool {
	#partial switch state {
	case .Queued, .Running, .Needs_Clarification:
		return true
	}
	return false
}

// A cancel can be settled without evidence only while no dispatch has started.
cancel_settle_admit :: proc(state: Task_State, started: bool) -> bool {
	return state == .Cancel_Requested && !started
}

// A missing receipt is never evidence, so only an uncertain event at the exact
// generation with a receipt can be settled.
delivery_admit :: proc(uncertain, generation_matches, has_receipt: bool) -> bool {
	return uncertain && generation_matches && has_receipt
}

Outcome :: enum {
	Confirmed_No_Effect,
	Terminal_Failure,
}

parse_outcome :: proc(text: string) -> (Outcome, bool) {
	switch text {
	case "confirmed_no_effect":
		return .Confirmed_No_Effect, true
	case "terminal_failure":
		return .Terminal_Failure, true
	}
	return .Confirmed_No_Effect, false
}

EVIDENCE_CHARS :: 2000

// Borrows the first EVIDENCE_CHARS characters of valid UTF-8 text.
evidence_prefix :: proc(text: string) -> string {
	count := 0
	for i in 0 ..< len(text) {
		if text[i] & 0xc0 == 0x80 {continue}
		if count == EVIDENCE_CHARS {return text[:i]}
		count += 1
	}
	return text
}

evidence_admit :: proc(text: string) -> bool {
	return len(strings.trim_space(text)) > 0
}

// The only owner that may launch a specialist task.
RUNNER_OWNER :: "specialist-runner"

Dispatch_State :: enum {
	Prepared,
	Running,
	Completed,
	Recovery_Required,
}

DISPATCH_STATE_NAMES := [Dispatch_State]string {
	.Prepared          = "prepared",
	.Running           = "running",
	.Completed         = "completed",
	.Recovery_Required = "recovery_required",
}

dispatch_state_name :: proc(state: Dispatch_State) -> string {
	return DISPATCH_STATE_NAMES[state]
}

parse_dispatch_state :: proc(text: string) -> (Dispatch_State, bool) {
	for name, state in DISPATCH_STATE_NAMES {
		if name == text {return state, true}
	}
	return .Prepared, false
}

// Declaration order is the launch order.
Launch_Phase :: enum {
	Preflighted,
	Launch_Authorized,
	Monitor_Bound,
	Node_Started,
}

launch_phase_rank :: proc(phase: Launch_Phase) -> int {
	return int(phase)
}

launch_phase_next :: proc(current, next: Launch_Phase) -> bool {
	return launch_phase_rank(next) == launch_phase_rank(current) + 1
}

Dispatch_Claim_Facts :: struct {
	task_state:                           Task_State,
	has_owner, owner_matches:             bool,
	has_dispatch:                         bool,
	dispatch_state:                       Dispatch_State,
	dispatch_task_matches, child_matches: bool,
}

// A launch consumes a queued task. An existing dispatch must still be the
// unstarted reservation of the same task and child session.
dispatch_claim_admit :: proc(facts: Dispatch_Claim_Facts) -> bool {
	if facts.task_state != .Queued {return false}
	if facts.has_owner && !facts.owner_matches {return false}
	if !facts.has_dispatch {return true}
	return facts.dispatch_state == .Prepared && facts.dispatch_task_matches && facts.child_matches
}

// A finish commits only against the exact run it started. A concurrent cancel
// changes both the state and the version.
finish_admit :: proc(task_state: Task_State, owner_matches, version_matches, dispatch_running: bool) -> bool {
	return task_state == .Running && owner_matches && version_matches && dispatch_running
}

lease_acquire_admit :: proc(has_holder, expired: bool, generation: i64) -> (next_generation: i64, ok: bool) {
	if has_holder && !expired {return 0, false}
	return next_version(generation)
}

// Renewal and release need the same holder at the same generation.
lease_hold_admit :: proc(holder_matches, generation_matches: bool) -> bool {
	return holder_matches && generation_matches
}

Reconcile_Facts :: struct {
	has_receipt, receipt_matches:                bool,
	linked, version_matches, recovery_required: bool,
}

Reconcile_Decision :: enum {
	Apply,
	Replay,
	Conflict,
	Missing,
	Version_Conflict,
	Invalid_State,
}

// The durable receipt is consulted first so that an exact retry stays a success
// after the task has moved on.
reconcile_decide :: proc(facts: Reconcile_Facts) -> Reconcile_Decision {
	if facts.has_receipt {
		return .Replay if facts.receipt_matches else .Conflict
	}
	if !facts.linked {return .Missing}
	if !facts.version_matches {return .Version_Conflict}
	if !facts.recovery_required {return .Invalid_State}
	return .Apply
}
