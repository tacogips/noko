package taskcommand

// The decision taken inside the write transaction before any row changes.
// odin/taskcommand/proofs/TaskCommand.lean states the same relation.

// The largest counter that fits the signed database columns.
MAX_COUNTER :: max(i64)

Choice :: enum u8 {
	Accept,
	Reject,
	Rerun,
	Cancel,
}

Refusal :: enum u8 {
	None,
	Version_Conflict,
	Cancellation_Pending,
	Not_Deciding,
	Superseded_Attempt,
	Attempt_Busy,
	Reservation_Pending,
	Completion_Unmet,
	Version_Overflow,
	Handover_Unavailable,
	Questions_Missing,
	Question_Unknown,
	Question_Duplicate,
	Answer_Mismatch,
	Schema_Unsupported,
}

Effect :: enum u8 {
	None,
	Cancel_Request,
	Succeed,
	Fail,
	Schedule,
}

// What one immediate transaction observed about the task and its latest attempt.
Facts :: struct {
	needs_decision:      bool,
	version:             i64,
	expected:            u64,
	fence:               i64,
	superseded_by_fence: i64,
	reconciled:          bool, // the latest attempt is reconciled
	latest:              bool, // no other attempt has this generation or a newer one
	busy:                bool, // a prepared or running attempt or an active lease
	reserved:            bool, // an unconsumed reservation
	cancel_pending:      bool,
	accept_clear:        bool, // guard and completion evidence admit acceptance
}

Verdict :: struct {
	refusal: Refusal,
	effect:  Effect,
	version: i64, // after the effect
	fence:   i64, // never changed by a decision
}

decide :: proc(choice: Choice, f: Facts) -> Verdict {
	r := Refusal.None
	version_matches := f.version >= 0 && u64(f.version) == f.expected
	if choice == .Cancel {
		switch {
		case !version_matches: r = .Version_Conflict
		case f.cancel_pending: r = .Cancellation_Pending
		}
		return {refusal = r, effect = .Cancel_Request if r == .None else .None, version = f.version, fence = f.fence}
	}
	switch {
	case !f.needs_decision: r = .Not_Deciding
	case !version_matches: r = .Version_Conflict
	case !f.latest || !f.reconciled: r = .Superseded_Attempt
	case f.superseded_by_fence != f.fence: r = .Superseded_Attempt
	case f.busy: r = .Attempt_Busy
	case f.reserved: r = .Reservation_Pending
	case f.cancel_pending: r = .Cancellation_Pending
	case choice == .Accept && !f.accept_clear: r = .Completion_Unmet
	case f.version >= MAX_COUNTER: r = .Version_Overflow
	}
	if r != .None {return {refusal = r, version = f.version, fence = f.fence}}
	effect := Effect.Schedule
	if choice == .Accept {
		effect = .Succeed
	} else if choice == .Reject {
		effect = .Fail
	}
	return {effect = effect, version = f.version + 1, fence = f.fence}
}

// What one immediate transaction observed about a human answer and its packet.
// The packet digest and any continuation are verified before these facts exist.
Answer_Facts :: struct {
	sealed:  bool, // the packet status is sealed
	listed:  bool, // the packet lists questions
	matches: int, // questions with the given id
	schema:  Schema_Result,
	linked:  bool, // the packet names its attempt and source session
	waiting: bool, // the task is waiting and its row is consistent
	version: i64,
	fence:   i64,
}

// An admitted answer schedules the task once and never changes its fence.
decide_answer :: proc(f: Answer_Facts) -> Verdict {
	r := Refusal.None
	switch {
	case !f.sealed: r = .Handover_Unavailable
	case !f.listed: r = .Questions_Missing
	case f.matches == 0: r = .Question_Unknown
	case f.matches > 1: r = .Question_Duplicate
	case f.schema == .Rejected: r = .Answer_Mismatch
	case f.schema == .Unsupported: r = .Schema_Unsupported
	case !f.linked || !f.waiting || f.version < 0: r = .Version_Conflict
	case f.version >= MAX_COUNTER: r = .Version_Overflow
	}
	if r != .None {return {refusal = r, version = f.version, fence = f.fence}}
	return {effect = .Schedule, version = f.version + 1, fence = f.fence}
}

refusal_message :: proc(r: Refusal) -> string {
	switch r {
	case .None: return ""
	case .Version_Conflict: return "task version conflict"
	case .Cancellation_Pending: return "cancellation is pending"
	case .Not_Deciding: return "task does not need a decision"
	case .Superseded_Attempt: return "latest attempt cannot be decided"
	case .Attempt_Busy: return "task attempt is still active"
	case .Reservation_Pending: return "task reservation is pending"
	case .Completion_Unmet: return "completion is not satisfied"
	case .Version_Overflow: return "task version overflow"
	case .Handover_Unavailable: return "handover is not available for this task"
	case .Questions_Missing: return "invalid answer schema: handover questions are missing"
	case .Question_Unknown: return "invalid answer schema: question not found"
	case .Question_Duplicate: return "invalid answer schema: duplicate question identifier"
	case .Answer_Mismatch: return "answer does not match"
	case .Schema_Unsupported: return "unsupported answer schema"
	}
	return "task transition conflict"
}

choice_name :: proc(c: Choice) -> string {
	switch c {
	case .Accept: return "accept"
	case .Reject: return "reject"
	case .Rerun: return "rerun"
	case .Cancel: return "cancel"
	}
	return ""
}

effect_state :: proc(e: Effect) -> string {
	switch e {
	case .Succeed: return "succeeded"
	case .Fail: return "failed"
	case .Schedule: return "scheduled"
	case .None, .Cancel_Request: return ""
	}
	return ""
}
