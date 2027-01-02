package desktopimage

init :: proc() -> Machine {
	return {record(.Init, {}, {phase = .Idle, orig_stage = .Stage_Bytes, orig_install = .A}, .Ready)}
}

snapshot :: proc(machine: Machine) -> Row {
	return machine._current
}

request :: proc(machine: Machine) -> (Request, bool) {
	row := machine._current
	if row.requested == .None do return {}, false
	return {row.s.attempt, row.requested}, true
}

// The return value reports whether a row was recorded. Check its reply for
// acceptance and request() for the next dispatch.
complete :: proc(machine: ^Machine, issued: Request, outcome: Outcome) -> bool {
	return step(machine, .Complete, {issued, outcome})
}

// False means the invocation itself is invalid and no row was recorded.
// Valid invocations (including duplicate, foreign and late callbacks) produce
// a row even when protocol policy refuses them and the state stutters.
step :: proc(machine: ^Machine, op: Operation, input: Input = {}) -> bool {
	if machine == nil || machine._current.s.phase == .Invalid || !valid_input(op, input) {
		return false
	}
	before := machine._current
	s := before.s
	reply: Reply
	switch op {
	case .Invalid, .Init:
		return false
	case .Begin:
		reply = .Refused
		if s.phase == .Idle {
			s.phase = .Active
			s.attempt = input.request.attempt
			s.progress.custody = true
			reply = .Started
		}
	case .Complete:
		machine._current = complete_event(s, input, eligible, observation_matches)
		return true
	case .Crash, .Lost_Acknowledgement, .Cancel, .Custody_Lost, .Expired, .Restart:
		if op == .Restart && s.phase != .Active {
			s.progress.custody = false
			reply = .Observed
		} else if s.phase == .Active {
			// Restart during a live attempt is recorded as a crash.
			stop_op := Operation.Crash if op == .Restart else op
			reason: Reply = .Unknown if stop_op == .Crash || stop_op == .Lost_Acknowledgement else .Failed
			s = interrupted(s, {{effect = before.requested}, {}}, reason, false)
			if stop_op == .Crash || stop_op == .Custody_Lost do s.progress.custody = false
			reply = .Recovery if s.phase == .Recovery else .Failed
			machine._current = record(stop_op, input, s, reply)
			return true
		} else {
			reply = .Refused
		}
	case .Contain:
		reply = .Refused
		if s.phase == .Recovery && s.cleanup == .Pending {
			reply = completion_reply(input.outcome.completion)
			if input.outcome.completion == .Clean {
				s.cleanup = .Contained
				if s.mounted.status != .None do s.mounted.status = .Detached
				reply = .Contained
			}
		}
	case .Observe:
		reply = .Observed
	}
	machine._current = record(op, input, s, reply)
	return true
}

@(private)
valid_input :: proc(op: Operation, input: Input) -> bool {
	r, o := input.request, input.outcome
	result := o.completion >= .Clean && o.completion <= .Unknown
	switch op {
	case .Init, .Invalid:
		return false
	case .Begin:
		return (r.attempt == .A || r.attempt == .B) && r.effect == .None && o == {}
	case .Complete:
		// None is meaningful for a duplicate before the first completion and
		// a late callback after a terminal state without a stopped boundary.
		return (r.attempt == .A || r.attempt == .B) && r.effect <= .Receipt && result &&
		       o.observed <= .Stapled_Image_B && o.binding <= .Stapled_Image_B
	case .Contain:
		return result && input == {outcome = {completion = o.completion}}
	case .Crash, .Lost_Acknowledgement, .Cancel, .Custody_Lost, .Expired, .Restart, .Observe:
		return input == {}
	}
	return false
}

@(private)
record :: proc(op: Operation, input: Input, s: State, reply: Reply) -> Row {
	next := Effect(s.progress.count + 1) if s.phase == .Active && s.progress.custody else Effect.None
	return {op, input, s, reply, next}
}

@(private)
grant_right :: proc(e: Effect) -> u8 {
	if e <= .Produce_Grant do return 0
	if e <= .Verify_Grant do return 1
	if e <= .Handoff_Grant do return 2
	return 3
}

@(private)
eligible :: proc(s: State, r: Request) -> bool {
	return s.phase == .Active && s.progress.custody && r.attempt == s.attempt &&
	       u8(r.effect) == s.progress.count + 1 && s.progress.consumed == grant_right(r.effect)
}

@(private)
completion_reply :: proc(result: Completion) -> Reply {
	switch result {
	case .Clean: return .Accepted
	case .Failed: return .Failed
	case .Unknown: return .Unknown
	case .None: return .Invalid
	}
	return .Invalid
}

@(private)
complete_event :: proc(
	s: State, input: Input,
	admitted: proc(State, Request) -> bool,
	matches: proc(State, Input) -> bool,
) -> Row {
	if !admitted(s, input.request) do return record(.Complete, input, s, .Refused)
	if input.outcome.completion != .Clean {
		reply := completion_reply(input.outcome.completion)
		return record(.Complete, input, interrupted(s, input, reply, true), reply)
	}
	if !matches(s, input) {
		return record(.Complete, input, interrupted(s, input, .Refused, true), .Refused)
	}
	return record(.Complete, input, successful(s, input), .Accepted)
}

@(private)
successful :: proc(before: State, input: Input) -> State {
	s := before
	e := input.request.effect
	value, binding := input.outcome.observed, input.outcome.binding
	s.progress.count += 1
	s.progress.last = e
	#partial switch e {
	case .Produce_Grant: s.progress.consumed = 1
	case .Verify_Grant: s.progress.consumed = 2
	case .Handoff_Grant: s.progress.consumed = 3
	case .Private_Copy: s.content.app = .Stage_Bytes
	case .Sign_Outer: s.content.app = .Signed_App
	case .App_Staple: s.content.app = value
	case .App_Zip: s.content.zip = value
	case .App_Accept: s.app_result = {Submission_ID(value), binding, false}
	case .App_Ticket: s.app_result.validated = true
	case .Freeze_App: s.content.frozen = value
	case .Create_Dmg: s.content.image = .Unsigned_Image
	case .Sign_Dmg: s.content.image = .Signed_Image
	case .Dmg_Accept: s.dmg_result = {Submission_ID(value), binding, false}
	case .Dmg_Staple: s.content.image = value
	case .Dmg_Ticket: s.dmg_result.validated = true
	case .Attach_Production, .Attach_Candidate, .Attach_Copy:
		s.mounted.status = .Open
		s.mounted.observed = .Absent
	case .Observe_Production, .Observe_Candidate, .Observe_Copy:
		s.mounted.status = .Checked
		s.mounted.observed = value
	case .Detach_Production, .Detach_Candidate, .Detach_Copy:
		s.mounted.status = .Detached
		s.mounted.detaches += 1
	case .Measure_Final: s.content.measured = value
	case .Checksum: s.content.checksum_revision = value
	case .Manifest:
		s.content.manifest_attempt = Attempt(binding)
		s.content.manifest_revision = value
	case .Review_Approval:
		s.publication.approved_attempt = Attempt(value)
		s.publication.approved_destination = binding
	case .Cask: s.content.cask_revision = value
	case .Move:
		s.publication.destination = .Moved
		s.publication.moves += 1
	case .Receipt:
		s.phase = .Received
		s.publication.receipt_attempt = Attempt(value)
	}
	return s
}

@(private)
interrupted :: proc(before: State, input: Input, reason: Reply, invoked: bool) -> State {
	s := before
	e, value := input.request.effect, input.outcome.observed
	uncertain := reason == .Unknown
	attach_at_risk := invoked && is_attach(e) && (uncertain || reason == .Refused)
	mount_at_risk := s.mounted.status == .Open || s.mounted.status == .Checked || attach_at_risk
	if attach_at_risk || (invoked && is_detach(e) && uncertain) do s.mounted.status = .Unknown
	if invoked && e == .Move && uncertain {
		s.publication.destination = .Unknown
	} else if e == .Move && reason == .Refused && value == .Occupied {
		s.publication.destination = .Occupied
	}
	if invoked && uncertain && (e == .App_Accept || e == .Dmg_Accept) {
		s.reconciliation.submission = e
		if value == .A || value == .B do s.reconciliation.id = Submission_ID(value)
	}
	if invoked && reason == .Refused && value == .Changed_Bytes do s.reconciliation.drift = e

	s.progress.stopped_at = e
	s.progress.cut = s.progress.count
	if uncertain || mount_at_risk || s.publication.moves == 1 {
		s.phase = .Recovery
		s.cleanup = .Pending
	} else {
		s.phase = .Refused if reason == .Refused else .Failed
		s.cleanup = .None
	}
	return s
}
