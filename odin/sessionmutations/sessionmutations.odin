package sessionmutations

// The typed decision of the public stopSession, resumeSession and
// continueSession mutations (docs/migration/noko-graphql-session-mutations.md).
// One synchronous `execute` over a borrowed write authority and typed owner
// callbacks, shared by the control host and a web host. No IO, transport,
// Darwin or provider import. Counts and rights stay in odin/controlsession.

import cs "../controlsession"

Verb :: enum u8 {
	Stop,
	Resume,
	Continue,
}

// The operator's frozen launch tuple. Strings are borrowed.
Binding :: struct {
	verb:        Verb,
	workflow_id: string,
	session_id:  string,
	question:    bool, // continueSession bound to one pending Boolean question
}

// The measured shape of the continueSession input object.
Input_Shape :: enum u8 {
	Absent,
	Empty,
	Answer_True,
	Answer_False,
	Other,
}

// What one request asserted. Strings are borrowed for the call.
Request :: struct {
	verb:         Verb,
	workflow_id:  string,
	session_id:   string,
	has_reason:   bool, // a non-null reason, even empty
	has_manager:  bool, // a non-null managerSessionId, even empty
	acknowledged: int, // entries of acknowledgeInterruptedExecutions
	input:        Input_Shape,
}

Owner_Action :: enum u8 {
	Cancel,
	Resume,
	Continue,
}

Head_Outcome :: enum u8 {
	Pending,
	Succeeded,
	Workflow_Failed,
	Cancelled,
	Unknown, // infrastructure or ambiguous, never a success
}

Read_Status :: enum u8 {
	Confirmed,
	Absent, // no such run, or not bound to this workflow
	Failed, // unstable or damaged evidence
}

// One confirmed read of the bound run. parent is zero for a plain run.
Observation :: struct {
	status:       Read_Status,
	revision:     u64,
	outcome:      Head_Outcome,
	parent, root: u64,
}

// What the one guarded write reported.
Write_Result :: struct {
	confirmed: bool,
	revision:  u64,
	terminal:  bool,
}

// The owner of the run. ctx is borrowed for one synchronous execute. dispatch
// must take its admission from the same authority with cs_admit.
Owner :: struct {
	ctx:      rawptr,
	observe:  proc(ctx: rawptr) -> Observation,
	dispatch: proc(ctx: rawptr, action: Owner_Action, answer: bool) -> Write_Result,
	live:     proc(ctx: rawptr) -> bool,
}

Code :: enum u8 {
	None,
	Unsupported_Override,
	Continuation_Unsupported,
	Scope_Insufficient,
	Session_Not_Running,
	Execution_Read_Failed,
	Execution_Failed,
	Control_Unavailable,
}

code_name :: proc "contextless" (code: Code) -> string {
	switch code {
	case .None: return ""
	case .Unsupported_Override: return "UNSUPPORTED_OVERRIDE"
	case .Continuation_Unsupported: return "CONTINUATION_UNSUPPORTED"
	case .Scope_Insufficient: return "scope_insufficient"
	case .Session_Not_Running: return "SESSION_NOT_RUNNING"
	case .Execution_Read_Failed: return "EXECUTION_READ_FAILED"
	case .Execution_Failed: return "EXECUTION_FAILED"
	case .Control_Unavailable: return "SESSION_CONTROL_UNAVAILABLE"
	}
	return ""
}

Status :: enum u8 {
	None,
	Found,
	Completed,
	Cancelled,
	Failed,
	Running,
}

status_name :: proc "contextless" (status: Status) -> string {
	switch status {
	case .None: return ""
	case .Found: return "found"
	case .Completed: return "completed"
	case .Cancelled: return "cancelled"
	case .Failed: return "failed"
	case .Running: return "running"
	}
	return ""
}

Diagnostic :: enum u8 {
	None,
	Cancelled_Session,
	Input_After_Completed,
	Input_After_Cancelled,
}

// Room for the longest diagnostic with a twenty digit session ID.
DIAGNOSTIC_BYTES :: 192

// The safe diagnostic text written into storage. Empty for None.
diagnostic_text :: proc "contextless" (diagnostic: Diagnostic, session_id: string, storage: []u8) -> string {
	head, id, tail: string
	switch diagnostic {
	case .None:
		return ""
	case .Cancelled_Session:
		head, id = "session ", session_id
		tail = " is cancelled and cannot be resumed; rerun from a step with noko workflow rerun"
	case .Input_After_Completed:
		head = "session is already completed; the continuation input was not delivered"
	case .Input_After_Cancelled:
		head = "session is already cancelled; the continuation input was not delivered"
	}
	n := copy(storage, head)
	n += copy(storage[n:], id)
	n += copy(storage[n:], tail)
	return string(storage[:n])
}

// The typed answer. A code other than None is a GraphQL error with null data
// and every other member is zero.
Reply :: struct {
	code:         Code,
	accepted:     bool,
	result:       Status,
	session:      Status,
	diagnostic:   Diagnostic,
	parent, root: u64,
}

// The write scope of a launch tuple. An empty continuation is a resume.
scope :: proc "contextless" (binding: Binding) -> cs.Operation {
	switch binding.verb {
	case .Stop: return .Cancel
	case .Resume: return .Resume
	case .Continue: return .Continue if binding.question else .Resume
	}
	return .None
}

// Every check that needs no store. A refusal here reads and writes nothing.
precheck :: proc "contextless" (binding: Binding, request: Request) -> (action: Owner_Action, answer: bool, code: Code) {
	if request.verb != binding.verb { return .Cancel, false, .Scope_Insufficient }
	if request.workflow_id != binding.workflow_id || request.session_id != binding.session_id {
		return .Cancel, false, .Session_Not_Running if binding.verb == .Stop else .Control_Unavailable
	}
	if request.has_reason || request.has_manager || request.acknowledged != 0 { return .Cancel, false, .Unsupported_Override }
	switch binding.verb {
	case .Stop:
		return .Cancel, false, .None
	case .Resume:
		return .Resume, false, .None
	case .Continue:
		if !binding.question {
			if request.input == .Empty { return .Resume, false, .None }
		} else if request.input == .Answer_True || request.input == .Answer_False {
			return .Continue, request.input == .Answer_True, .None
		}
	}
	return .Cancel, false, .Continuation_Unsupported
}

@(private)
refused :: proc "contextless" (code: Code) -> Reply {
	return {code = code}
}

@(private)
outcome_status :: proc "contextless" (outcome: Head_Outcome) -> Status {
	switch outcome {
	case .Pending: return .Running
	case .Succeeded: return .Completed
	case .Workflow_Failed: return .Failed
	case .Cancelled: return .Cancelled
	case .Unknown: return .None
	}
	return .None
}

// Retire the authority once the owner reports expiry. Retirement is permanent.
@(private)
still_live :: proc(authority: ^cs.Control, owner: Owner) -> bool {
	if !owner.live(owner.ctx) { _ = cs.cs_retire(authority) }
	return !authority.retired
}

// A finished head answers without a write.
@(private)
finished :: proc(authority: ^cs.Control, binding: Binding, owner: Owner, head: Observation) -> Reply {
	if binding.verb == .Stop { return refused(.Session_Not_Running) }
	if head.outcome != .Succeeded && head.outcome != .Cancelled { return refused(.Control_Unavailable) }
	status := outcome_status(head.outcome)
	reply := Reply{result = status, session = status, parent = head.parent, root = head.root}
	if !still_live(authority, owner) { return refused(.Control_Unavailable) }
	if binding.question {
		reply.diagnostic = .Input_After_Completed if head.outcome == .Succeeded else .Input_After_Cancelled
	} else if head.outcome == .Cancelled {
		reply.diagnostic = .Cancelled_Session
	} else {
		generation := authority.generation
		if !cs.cs_observe_terminal(authority, generation, head.revision, true) || !cs.cs_reply(authority, generation) {
			return refused(.Control_Unavailable)
		}
		reply.accepted = true
	}
	return reply
}

// Answer one request. At most one guarded write is dispatched and success needs
// an owner admission, a confirmed write and an agreeing readback.
execute :: proc(authority: ^cs.Control, generation: u64, binding: Binding, request: Request, owner: Owner) -> Reply {
	action, answer, code := precheck(binding, request)
	if code != .None { return refused(code) }
	if authority == nil || generation == 0 || generation != authority.generation || authority.op != scope(binding) {
		return refused(.Scope_Insufficient)
	}
	if owner.observe == nil || owner.dispatch == nil || owner.live == nil { return refused(.Scope_Insufficient) }
	if !cs.cs_reserve(authority, generation) || !still_live(authority, owner) { return refused(.Control_Unavailable) }
	stop := binding.verb == .Stop
	head := owner.observe(owner.ctx)
	switch head.status {
	case .Confirmed:
	case .Absent: return refused(.Session_Not_Running if stop else .Control_Unavailable)
	case .Failed: return refused(.Execution_Read_Failed if stop else .Control_Unavailable)
	}
	if head.revision != authority.revision { return refused(.Control_Unavailable) }
	if head.outcome != .Pending { return finished(authority, binding, owner, head) }
	if !still_live(authority, owner) || !cs.cs_dispatch(authority, generation) { return refused(.Control_Unavailable) }

	written := owner.dispatch(owner.ctx, action, answer)
	unconfirmed: Code = .Execution_Failed if stop else .Control_Unavailable
	confirmed := written.confirmed && authority.admissions == 1 && written.revision >= head.revision
	after: Observation
	if confirmed {
		after = owner.observe(owner.ctx)
		confirmed = after.status == .Confirmed && after.revision == written.revision && after.outcome != .Unknown &&
			(after.outcome != .Pending) == written.terminal && after.parent == head.parent && after.root == head.root &&
			(!stop || after.outcome == .Cancelled)
	}
	if !cs.cs_settle(authority, generation, confirmed) || !confirmed { return refused(unconfirmed) }
	// Late success is suppressed.
	if !still_live(authority, owner) || !cs.cs_reply(authority, generation) { return refused(unconfirmed) }
	return Reply{accepted = true, result = .Found, session = outcome_status(after.outcome), parent = after.parent, root = after.root}
}
