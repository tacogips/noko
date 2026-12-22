package main

// ITF replay runner for odin/typedrun/typedrun.qnt.
//
// Trace text is untrusted data. Names are decoded to enums and integers are
// range checked. decision and mayPublish come from the public production
// decisions of typedrun with decoded inputs only. Phase and counters are the
// runner's own bookkeeping of the model actions and certify no production IO.
// The principal check is also the runner's own. Host tests cover it.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import tr ".."

STATE_VARS := [?]string {
	"operation", "phase", "attempts", "admissions", "starts", "terminals", "replies", "writes", "mode", "rights",
	"rootCount", "variablesState", "patchState", "priorInvalid", "priorUnbound", "mismatch", "identityEvidence",
	"decision", "mayPublish",
}

Op :: enum u8 {
	Init,
	Authenticate,
	Refuse,
	Reserve,
	Admit,
	Create,
	Confirm,
	Answer,
	Lose,
	Release,
}

Shape :: enum u8 {
	Absent,
	Null,
	Empty,
	One,
	Many,
	Scalar,
}

Phase :: enum u8 {
	Ready,
	Authenticated,
	Refused,
	Reserved,
	Admitted,
	Started,
	Confirmed,
	Answered,
	Uncertain,
	Released,
}

Verdict :: enum u8 {
	Pending,
	None,
	Unauthenticated,
	Roots,
	Validation,
	Unsupported,
	Resolver,
	Internal,
}

Request :: struct {
	rerun, rights:    bool,
	roots:            int,
	variables, patch: Shape,
	invalid, unbound: bool,
	differs:          bool,
	identity:         bool,
}

Action :: struct {
	op:      Op,
	request: Request,
}

Observed :: struct {
	phase:       Phase,
	attempts:    int,
	admissions:  int,
	starts:      int,
	terminals:   int,
	replies:     int,
	writes:      int,
	decision:    Verdict,
	may_publish: bool,
}

State :: struct {
	using observed: Observed,
	request:        Request,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

named :: proc(row: q.Record, field: string, names: []string) -> (int, q.Decode_Error) {
	text, e := q.expect_string(q.field_value(row, field))
	if e != nil { return 0, q.in_field(e, field) }
	for name, i in names {
		if name == text { return i, nil }
	}
	return 0, fault("unknown name")
}

counted :: proc(row: q.Record, field: string) -> (int, q.Decode_Error) {
	x, e := q.expect_int(q.field_value(row, field), int)
	if e != nil { return 0, q.in_field(e, field) }
	if x < 0 || x > 8 { return 0, fault("count outside the model alphabet") }
	return x, nil
}

flag :: proc(row: q.Record, field: string) -> (bool, q.Decode_Error) {
	b, e := q.expect_bool(q.field_value(row, field))
	if e != nil { return false, q.in_field(e, field) }
	return b, nil
}

OP_NAMES := [?]string{"init", "authenticate", "refuse", "reserveReplies", "admitOwner", "createRun", "confirmTerminal", "answerData", "loseEvidence", "releaseSession"}
SHAPE_NAMES := [?]string{"absent", "null", "empty", "one", "many", "scalar"}
PHASE_NAMES := [?]string{"Ready", "Authenticated", "Refused", "Reserved", "Admitted", "Started", "Confirmed", "Answered", "Uncertain", "Released"}
VERDICT_NAMES := [?]string{"pending", "none", "unauthenticated", "roots", "validation", "unsupported", "resolver", "internal"}
MODE_NAMES := [?]string{"execute", "rerun"}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (action: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	action.op = Op(named(row, "operation", OP_NAMES[:]) or_return)
	// Only authentication takes inputs.
	if action.op != .Authenticate { return }
	r := &action.request
	r.rerun = (named(row, "mode", MODE_NAMES[:]) or_return) == 1
	r.rights = flag(row, "rights") or_return
	r.roots = counted(row, "rootCount") or_return
	r.variables = Shape(named(row, "variablesState", SHAPE_NAMES[:]) or_return)
	r.patch = Shape(named(row, "patchState", SHAPE_NAMES[:]) or_return)
	r.invalid = flag(row, "priorInvalid") or_return
	r.unbound = flag(row, "priorUnbound") or_return
	r.differs = flag(row, "mismatch") or_return
	r.identity = flag(row, "identityEvidence") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Observed, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.phase = Phase(named(row, "phase", PHASE_NAMES[:]) or_return)
	r.attempts = counted(row, "attempts") or_return
	r.admissions = counted(row, "admissions") or_return
	r.starts = counted(row, "starts") or_return
	r.terminals = counted(row, "terminals") or_return
	r.replies = counted(row, "replies") or_return
	r.writes = counted(row, "writes") or_return
	r.decision = Verdict(named(row, "decision", VERDICT_NAMES[:]) or_return)
	r.may_publish = flag(row, "mayPublish") or_return
	return
}

// What the host would measure after coercion.
measured :: proc(shape: Shape) -> tr.Object_Field {
	switch shape {
	case .Absent, .Null: return {}
	case .Empty:         return {present = true, is_object = true}
	case .One:           return {present = true, is_object = true, members = 1}
	case .Many:          return {present = true, is_object = true, members = 3}
	case .Scalar:        return {present = true}
	}
	return {}
}

decide :: proc(r: Request) -> Verdict {
	if !r.rights { return .Unauthenticated }
	// The model offers a caller limit of eight root fields.
	if r.roots > tr.root_limit(8) { return .Roots }
	if !tr.probed_once(r.roots) { return .Validation }
	refusal: tr.Refusal
	if r.rerun {
		refusal = tr.decide_rerun({workflow_equal = true, session_equal = true, step_equal = !r.differs, has_manager = r.unbound, bad_budget = r.invalid})
	} else {
		refusal = tr.decide_execute({
			name_equal = !r.differs, bad_object = r.invalid, unbound = r.unbound,
			runtime_variables = measured(r.variables), node_patch = measured(r.patch),
		})
	}
	switch refusal {
	case .None:        return .None
	case .Validation:  return .Validation
	case .Unsupported: return .Unsupported
	case .Resolver:    return .Resolver
	}
	return .Internal
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	s^ = {}
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	switch action.op {
	case .Init:
		return false
	case .Authenticate:
		if s.phase != .Ready { return false }
		s.request = action.request
		s.phase = .Authenticated
		s.attempts += 1
		s.decision = decide(s.request)
		s.may_publish = false
	case .Refuse:
		if s.phase != .Ready && s.phase != .Authenticated && s.phase != .Reserved { return false }
		s.phase = .Refused
	case .Reserve:
		// A refusing decision makes a later reservation a divergence.
		if s.phase != .Authenticated || s.decision != .None { return false }
		s.phase = .Reserved
	case .Admit:
		if s.phase != .Reserved { return false }
		s.phase = .Admitted
		s.admissions += 1
	case .Create:
		if s.phase != .Admitted { return false }
		s.phase = .Started
		s.starts += 1
		s.writes += 1
	case .Confirm:
		if s.phase != .Started { return false }
		s.phase = .Confirmed
		s.terminals += 1
		s.may_publish = tr.publishable(true, s.request.identity, true)
	case .Answer:
		if s.phase != .Confirmed || !s.may_publish { return false }
		s.phase = .Answered
		s.replies += 1
	case .Lose:
		if s.phase != .Admitted && s.phase != .Started && s.phase != .Confirmed { return false }
		s.phase = .Uncertain
	case .Release:
		if s.phase != .Refused && s.phase != .Answered && s.phase != .Uncertain { return false }
		s.phase = .Released
	}
	return true
}

compare :: proc(s: ^State, expected: Observed, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "phase", expected.phase, s.phase)
	ok = q.check_field(diffs, "attempts", expected.attempts, s.attempts) && ok
	ok = q.check_field(diffs, "admissions", expected.admissions, s.admissions) && ok
	ok = q.check_field(diffs, "starts", expected.starts, s.starts) && ok
	ok = q.check_field(diffs, "terminals", expected.terminals, s.terminals) && ok
	ok = q.check_field(diffs, "replies", expected.replies, s.replies) && ok
	ok = q.check_field(diffs, "writes", expected.writes, s.writes) && ok
	ok = q.check_field(diffs, "decision", expected.decision, s.decision) && ok
	ok = q.check_field(diffs, "mayPublish", expected.may_publish, s.may_publish) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	return OP_NAMES[int(action.op)]
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Observed, Action){
		name            = "typedrun",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
