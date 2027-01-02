package taskcommand

// The pure decisions of `noko task run ID`: stored input checks, admission
// before the first step, lease liveness, settlement, cancellation, abort,
// recovery and the exit code. odin/taskcommand/proofs/TaskRun.lean states the
// admission, settlement and close rules.

import "core:strconv"

Run_Refusal :: enum u8 {
	None,
	Not_Runnable,
	Version_Conflict,
	Counter_Overflow,
	Attempt_Busy,
	Reservation_Pending,
	Cancellation_Pending,
	Dependency_Unmet,
	Placement_Unsupported,
	Guard_Unsupported,
	Rerun_Required,
	Lease_Lost,
	Not_Terminal,
	Interrupted,
	Guard_Exhausted,
	Guard_Evidence_Unavailable,
}

// Admission and settlement each advance version and fence once.
RUN_COUNTER_HEADROOM :: 2

Admit_Facts :: struct {
	preflighted:        bool, // the registered workflow and every callee passed
	runnable_state:     bool, // ready or scheduled
	scheduled:          bool, // the state a full rerun leaves
	consistent:         bool, // indexed columns and payload agree
	version:            i64,
	expected:           i64, // the version preflight read
	fence:              i64,
	busy:               bool, // a prepared or running attempt or an active lease
	reserved:           bool,
	cancel_pending:     bool,
	dependencies_met:   bool,
	local_placement:    bool,
	guard_supported:    bool,
	prior_attempt:      bool,
	prior_latest:       bool, // no other attempt has this generation or a newer one
	prior_generation:   i64,
	prior_reconciled:   bool,
	prior_superseded:   i64,
	rerun_authorized:   bool,
}

Advance :: struct {
	refusal: Run_Refusal,
	version: i64, // after the effect, unchanged on refusal
	fence:   i64,
}

admit :: proc(f: Admit_Facts) -> Advance {
	return admit_checked(f, .None if f.guard_supported else .Guard_Unsupported)
}

admit_with_policy :: proc(f: Admit_Facts, assessment: Policy_Assessment) -> Advance {
	refusal := Run_Refusal.None
	switch {
	case assessment.phase != .Candidate: refusal = .Guard_Evidence_Unavailable
	case assessment.validity == .Unsupported: refusal = .Guard_Unsupported
	case assessment.validity != .Valid: refusal = .Guard_Evidence_Unavailable
	case len(assessment.violations) != 0: refusal = .Guard_Exhausted
	case len(assessment.missing) != 0: refusal = .Guard_Evidence_Unavailable
	}
	return admit_checked(f, refusal)
}

@(private = "file")
admit_checked :: proc(f: Admit_Facts, guard_refusal: Run_Refusal) -> Advance {
	r := Run_Refusal.None
	switch {
	case !f.preflighted || !f.runnable_state || !f.consistent: r = .Not_Runnable
	case f.version != f.expected: r = .Version_Conflict
	case f.version < 0 || f.fence < 0 || f.version > MAX_COUNTER - RUN_COUNTER_HEADROOM || f.fence > MAX_COUNTER - RUN_COUNTER_HEADROOM: r = .Counter_Overflow
	case f.busy: r = .Attempt_Busy
	case f.reserved: r = .Reservation_Pending
	case f.cancel_pending: r = .Cancellation_Pending
	case !f.dependencies_met: r = .Dependency_Unmet
	case !f.local_placement: r = .Placement_Unsupported
	case guard_refusal != .None: r = guard_refusal
	case f.prior_attempt && !rerun_admissible(f): r = .Rerun_Required
	}
	if r != .None {return {refusal = r, version = f.version, fence = f.fence}}
	return {version = f.version + 1, fence = f.fence + 1}
}

@(private = "file")
rerun_admissible :: proc(f: Admit_Facts) -> bool {
	return f.scheduled && f.prior_latest && f.prior_reconciled && f.prior_superseded == f.fence &&
		f.prior_generation >= 0 && f.prior_generation < MAX_COUNTER && f.rerun_authorized
}

// What a write made on behalf of a running attempt observed.
Lease_Facts :: struct {
	active:         bool,
	fence_matches:  bool, // lease and task carry the admitted fence
	digest_matches: bool,
	unexpired:      bool,
	cancel_pending: bool,
	interrupted:    bool,
}

// The exact owner, whether or not its lease has expired.
lease_owned :: proc(f: Lease_Facts) -> bool {
	return f.active && f.fence_matches && f.digest_matches
}

// Why this owner may not write. A cancellation is reported to the owner that
// can still act on it.
lease_stop :: proc(f: Lease_Facts) -> Run_Refusal {
	switch {
	case !lease_owned(f): return .Lease_Lost
	case f.cancel_pending: return .Cancellation_Pending
	case !f.unexpired: return .Lease_Lost
	case f.interrupted: return .Interrupted
	}
	return .None
}

lease_live :: proc(f: Lease_Facts) -> bool {
	return lease_stop(f) == .None
}

Session_Status :: enum u8 {
	Created,
	Running,
	Suspended,
	Completed,
	Failed,
	Cancelled,
}

SESSION_STATUS_NAMES := [Session_Status]string {
	.Created = "created", .Running = "running", .Suspended = "suspended",
	.Completed = "completed", .Failed = "failed", .Cancelled = "cancelled",
}

session_status_of :: proc(name: string) -> (Session_Status, bool) {
	for text, status in SESSION_STATUS_NAMES {
		if text == name {return status, true}
	}
	return .Created, false
}

LOOP_NOT_CONVERGING :: "loopNotConverging"

Settle_Facts :: struct {
	running:          bool, // task and attempt are running
	lease:            Lease_Facts,
	status:           Session_Status,
	completion_clear: bool, // no gate, criterion or human acceptance remains
	version:          i64,
	fence:            i64,
}

Settlement :: struct {
	using advance: Advance,
	state:         string, // the settled task state
}

@(private = "file")
refused :: proc(r: Run_Refusal, version, fence: i64) -> Settlement {
	return {advance = {refusal = r, version = version, fence = fence}}
}

@(private = "file")
close_attempt :: proc(state: string, version, fence: i64) -> Settlement {
	if version < 0 || fence < 0 || version >= MAX_COUNTER || fence >= MAX_COUNTER {
		return refused(.Counter_Overflow, version, fence)
	}
	return {advance = {version = version + 1, fence = fence + 1}, state = state}
}

// An expired but still unfenced lease cannot settle.
settle :: proc(f: Settle_Facts) -> Settlement {
	stop := settlement_stop(f)
	if stop != .None {return refused(stop, f.version, f.fence)}
	state := ""
	switch f.status {
	case .Completed: state = "succeeded" if f.completion_clear else "needsDecision"
	case .Failed: state = "failed"
	case .Suspended: state = "waiting"
	case .Created, .Running, .Cancelled:
		return refused(.Not_Terminal, f.version, f.fence)
	}
	return close_attempt(state, f.version, f.fence)
}

@(private = "file")
settlement_stop :: proc(f: Settle_Facts) -> Run_Refusal {
	if !f.running {return .Lease_Lost}
	return lease_stop(f.lease)
}

Policy_Settlement :: struct {
	settlement: Settlement,
	stop: bool,
	failure_kind: string,
}

@(private = "file")
policy_refusal :: proc(f: Settle_Facts, refusal: Run_Refusal) -> Policy_Settlement {
	return {settlement = refused(refusal, f.version, f.fence)}
}

settle_with_policy :: proc(f: Settle_Facts, assessment: Policy_Assessment) -> Policy_Settlement {
	if stop := settlement_stop(f); stop != .None {return policy_refusal(f, stop)}
	if f.status != .Completed && f.status != .Failed {return {settlement = settle(f)}}
	if assessment.phase != .Report || assessment.validity != .Valid {
		return policy_refusal(f, .Guard_Evidence_Unavailable)
	}
	if f.status != assessment.report_status {
		return policy_refusal(f, .Not_Terminal)
	}
	stop := assessment.hard_limit || (len(assessment.violations) != 0 && assessment.policy.action == .Fail)
	state := "needsDecision"
	switch {
	case stop: state = "failed"
	case f.status == .Completed && guards_clear(assessment) &&
	     completion_clear(assessment.completion) && !assessment.completion.human_required: state = "succeeded"
	case f.status == .Failed && !assessment.policy.active && guards_clear(assessment): state = "failed"
	}
	closed := close_attempt(state, f.version, f.fence)
	return {settlement = closed, stop = stop && closed.refusal == .None}
}

// Only a proved, revalidated live interrupt may settle a running prefix.
settle_live_guard :: proc(f: Settle_Facts, assessment: Policy_Assessment) -> Policy_Settlement {
	if stop := settlement_stop(f); stop != .None {return policy_refusal(f, stop)}
	if f.status != .Running {return policy_refusal(f, .Not_Terminal)}
	if assessment.phase != .Live || assessment.validity != .Valid {
		return policy_refusal(f, .Guard_Evidence_Unavailable)
	}
	state, failure := "", ""
	stop := false
	if assessment.hard_limit {
		state, failure, stop = "failed", "budgetExceeded", true
	} else {
		inactivity := false
		for entry in assessment.violations {inactivity ||= entry.code == .Inactivity}
		if !inactivity || assessment.policy.action == .Warn {return policy_refusal(f, .Not_Terminal)}
		stop = assessment.policy.action == .Fail
		state, failure = ("failed" if stop else "needsDecision"), "stalled"
	}
	closed := close_attempt(state, f.version, f.fence)
	if closed.refusal != .None {return {settlement = closed}}
	return {settlement = closed, stop = stop, failure_kind = failure}
}

// How an owner gives up an attempt that has not settled.
Close_Facts :: struct {
	running:       bool, // task and attempt are running
	lease:         Lease_Facts,
	human_decides: bool, // the task policy lets a person decide a failure
	version:       i64,
	fence:         i64,
}

// The pending cancellation of an owned attempt closes attempt and task.
cancel_run :: proc(f: Close_Facts) -> Settlement {
	if !f.running || !lease_owned(f.lease) {return refused(.Lease_Lost, f.version, f.fence)}
	if !f.lease.cancel_pending {return refused(.Not_Terminal, f.version, f.fence)}
	return close_attempt("cancelled", f.version, f.fence)
}

// A failed, interrupted or expired owner leaves a state that can be decided.
// version and fence are those the orphan fence produces.
abort_run :: proc(f: Close_Facts) -> Settlement {
	if !f.running || !lease_owned(f.lease) {return refused(.Lease_Lost, f.version, f.fence)}
	if f.lease.cancel_pending {return refused(.Cancellation_Pending, f.version, f.fence)}
	return close_attempt("needsDecision" if f.human_decides else "failed", f.version, f.fence)
}

// What a decision observes about a task left running by a fenced owner.
Recover_Facts :: struct {
	running:             bool,
	terminal:            bool, // the unique latest attempt is terminal
	fenced:              bool,
	superseded_by_fence: i64,
	task_fence:          i64,
	leased:              bool,
	cancel_pending:      bool,
}

recoverable :: proc(f: Recover_Facts) -> bool {
	return f.running && f.terminal && f.fenced && f.superseded_by_fence == f.task_fence && !f.leased && !f.cancel_pending
}

DEFAULT_LEASE_TTL_MS :: i64(300_000)
DEFAULT_HEARTBEAT_MS :: i64(15_000)
NANOS_PER_MILLI :: i64(1_000_000)

Lease_Policy :: struct {
	ttl_nanos, heartbeat_nanos: i64,
}

// A canonical non-negative decimal integer within i64.
counter_of :: proc(value: Json) -> (i64, bool) {
	if value.kind != .Number || len(value.text) == 0 {return 0, false}
	for i in 0 ..< len(value.text) {
		if value.text[i] < '0' || value.text[i] > '9' {return 0, false}
	}
	// An overflowing literal does not print back as written.
	n, parsed := strconv.parse_i64(value.text, 10)
	buf: [32]u8
	if !parsed || strconv.write_int(buf[:], n, 10) != value.text {return 0, false}
	return n, true
}

// guard.lease with the historical defaults. heartbeat must be under the ttl.
lease_policy :: proc(task: Json) -> (policy: Lease_Policy, ok: bool) {
	ttl, heartbeat := DEFAULT_LEASE_TTL_MS, DEFAULT_HEARTBEAT_MS
	guard, _ := json_get(task, "guard")
	if lease, given := json_get(guard, "lease"); given && lease.kind != .Null {
		if lease.kind != .Object {return}
		if value, set := json_get(lease, "ttlMs"); set {ttl = counter_of(value) or_return}
		if value, set := json_get(lease, "heartbeatMs"); set {heartbeat = counter_of(value) or_return}
	}
	if heartbeat <= 0 || heartbeat >= ttl || ttl > max(i64) / NANOS_PER_MILLI {return}
	return {ttl_nanos = ttl * NANOS_PER_MILLI, heartbeat_nanos = heartbeat * NANOS_PER_MILLI}, true
}

run_refusal_message :: proc(r: Run_Refusal) -> string {
	switch r {
	case .None: return ""
	case .Not_Runnable: return "task is not runnable"
	case .Version_Conflict: return "task version conflict"
	case .Counter_Overflow: return "task version overflow"
	case .Attempt_Busy: return "task attempt is still active"
	case .Reservation_Pending: return "task reservation is pending"
	case .Cancellation_Pending: return "cancellation is pending"
	case .Dependency_Unmet: return "task dependencies are not satisfied"
	case .Placement_Unsupported: return "unsupported task placement"
	case .Guard_Unsupported: return "unsupported task guard"
	case .Guard_Exhausted: return "task guard exhausted"
	case .Guard_Evidence_Unavailable: return "task guard evidence unavailable"
	case .Rerun_Required: return "a prior attempt requires a full rerun decision"
	case .Lease_Lost: return "task lease lost"
	case .Not_Terminal: return "session has not finished"
	case .Interrupted: return "task run interrupted"
	}
	return "task transition conflict"
}

EXIT_SUCCESS :: 0
EXIT_FAILURE :: 1
EXIT_NOT_CONVERGING :: 3
EXIT_SUSPENDED :: 5

// Lost ownership or an execution error is never reported as success.
run_exit_code :: proc(status: Session_Status, failure_kind: string, lease_lost, execution_failed, has_handover: bool) -> int {
	if lease_lost || execution_failed {return EXIT_FAILURE}
	#partial switch status {
	case .Completed: return EXIT_SUCCESS
	case .Suspended: return EXIT_SUSPENDED if has_handover else EXIT_FAILURE
	case .Failed: return EXIT_NOT_CONVERGING if failure_kind == LOOP_NOT_CONVERGING else EXIT_FAILURE
	}
	return EXIT_FAILURE
}
