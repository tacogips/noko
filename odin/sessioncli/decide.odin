package sessioncli

// The one decision over facts read from a single store snapshot. A mutating
// decision is only an authorization. The host adapter takes the session lock,
// reads the facts again and performs the effect under a revision fence
// (docs/migration/noko-legacy-sessioncli-compatibility.md).

Status :: enum u8 {
	Created,
	Running,
	Suspended,
	Completed,
	Failed,
	Cancelled,
}

STATUS_NAMES := [Status]string {
	.Created   = "created",
	.Running   = "running",
	.Suspended = "suspended",
	.Completed = "completed",
	.Failed    = "failed",
	.Cancelled = "cancelled",
}

status_of :: proc(word: string) -> (status: Status, ok: bool) {
	for candidate in Status {
		if STATUS_NAMES[candidate] == word {return candidate, true}
	}
	return .Created, false
}

// The one principal of in-process CLI operations.
LOCAL_OWNER :: "local:owner"

Owner :: enum u8 {
	Unrecorded,
	Local,
	Other,
}

Retirement :: enum u8 {
	Live,
	Session_Retired,
	Messages_Retired,
}

// The continuation message supplied by flags.
Input :: enum u8 {
	Absent,
	Empty,
	Nonempty,
}

// Every zero value denies the effect it guards.
Facts :: struct {
	action:                    Action,
	found:                     bool,
	status:                    Status,
	owner:                     Owner,
	retirement:                Retirement,
	locked:                    bool,
	input:                     Input,
	cancel_interrupted:        bool,
	acknowledged:              bool,
	// Facts below are only known under the session lock.
	revision_match:            bool,
	has_workflow:              bool,
	is_claimed:                bool,
	is_work_owned:             bool,
	is_fanout_child:           bool,
	has_interrupted_unknown:   bool,
	ack_matches:               bool,
	has_pending_conflict:      bool,
	same_continuation_present: bool,
	continuation_supported:    bool,
	target_step_valid:         bool,
}

// The zero value refuses.
Decision :: enum u8 {
	Refuse_Unavailable = 0,
	Show_Progress,
	Show_Step_Runs,
	Report_Completed,
	Report_Cancelled,
	Report_Undelivered,
	Refuse_Missing,
	Refuse_Retired,
	Refuse_Messages_Retired,
	Refuse_Locked,
	Refuse_Exclusive_Options,
	Cancel_Interrupted,
	Resume_Session,
	Continue_Append,
	Continue_Deduplicated,
	Rerun_Session,
	Refuse_Not_Interrupted,
	Refuse_Stale_Revision,
	Refuse_Interrupted_Ack,
	Refuse_Continue_Pending,
	Refuse_Continue_Unsupported,
	Refuse_Not_Settled,
	Refuse_Unknown_Step,
}

// The decisions that may write or execute.
mutates :: proc(decision: Decision) -> bool {
	#partial switch decision {
	case .Cancel_Interrupted, .Resume_Session, .Continue_Append, .Continue_Deduplicated, .Rerun_Session:
		return true
	}
	return false
}

@(private)
terminal :: proc(status: Status) -> bool {
	return status == .Completed || status == .Cancelled
}

@(private)
admission :: proc(f: Facts) -> (refusal: Decision, admitted: bool) {
	switch f.retirement {
	case .Session_Retired:
		return .Refuse_Retired, false
	case .Messages_Retired:
		return .Refuse_Messages_Retired, false
	case .Live:
	}
	if f.locked {return .Refuse_Locked, false}
	return .Refuse_Unavailable, true
}

// True when the request can only be answered under the session lock.
needs_recovery :: proc(f: Facts) -> bool {
	if !f.found || f.owner != .Local {return false}
	if _, admitted := admission(f); !admitted {return false}
	switch f.action {
	case .Rerun:
		return true
	case .Resume:
		if f.cancel_interrupted {return !f.acknowledged}
		return !terminal(f.status)
	case .Continue:
		return !terminal(f.status)
	case .Progress, .Step_Runs:
	}
	return false
}

@(private)
report :: proc(status: Status) -> Decision {
	return .Report_Completed if status == .Completed else .Report_Cancelled
}

@(private)
resume :: proc(f: Facts) -> Decision {
	if !f.has_workflow {return .Refuse_Unavailable}
	if !f.revision_match {return .Refuse_Stale_Revision}
	if (f.acknowledged || f.has_interrupted_unknown) && !f.ack_matches {return .Refuse_Interrupted_Ack}
	return .Resume_Session
}

@(private)
cancel :: proc(f: Facts) -> Decision {
	if f.acknowledged {return .Refuse_Exclusive_Options}
	if !f.revision_match {return .Refuse_Stale_Revision}
	if f.status != .Running || !f.is_claimed || f.is_work_owned || f.is_fanout_child {return .Refuse_Not_Interrupted}
	return .Cancel_Interrupted
}

@(private)
deliver :: proc(f: Facts) -> Decision {
	if !f.has_workflow {return .Refuse_Unavailable}
	if !f.revision_match {return .Refuse_Stale_Revision}
	settled := f.status == .Suspended || (f.status == .Running && !f.has_interrupted_unknown)
	if !settled {return .Refuse_Continue_Unsupported}
	if f.same_continuation_present {return .Continue_Deduplicated}
	if f.has_pending_conflict {return .Refuse_Continue_Pending}
	if !f.continuation_supported {return .Refuse_Continue_Unsupported}
	return .Continue_Append
}

@(private)
rerun :: proc(f: Facts) -> Decision {
	if !f.has_workflow {return .Refuse_Unavailable}
	if !f.revision_match {return .Refuse_Stale_Revision}
	if f.status == .Created || f.status == .Running {return .Refuse_Not_Settled}
	if !f.target_step_valid {return .Refuse_Unknown_Step}
	return .Rerun_Session
}

decide :: proc(f: Facts) -> Decision {
	if !f.found || f.owner == .Other {return .Refuse_Missing}
	#partial switch f.action {
	case .Progress:
		return .Show_Progress
	case .Step_Runs:
		return .Show_Step_Runs
	}
	if f.owner != .Local {return .Refuse_Missing}
	refusal, admitted := admission(f)
	if !admitted {return refusal}
	#partial switch f.action {
	case .Rerun:
		return rerun(f)
	case .Resume:
		if f.cancel_interrupted {return cancel(f)}
		if terminal(f.status) {return report(f.status)}
		return resume(f)
	case .Continue:
		if terminal(f.status) {
			return .Report_Undelivered if f.input == .Nonempty else report(f.status)
		}
		if f.input == .Nonempty {return deliver(f)}
		return resume(f)
	}
	return .Refuse_Unavailable
}
